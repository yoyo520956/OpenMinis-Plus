//
//  SnapshotManager.swift
//  Minis
//
//  [feat-opencode-import] Ported from opencode's snapshot subsystem
//  (packages/core/src/snapshot.ts + file-retention.ts + vcs/): before the
//  agent mutates a file we keep the PRE-WRITE bytes, so a bad edit is one tap
//  away from being undone instead of being unrecoverable.
//
//  What opencode does and what this does instead:
//    • opencode keeps a shadow git object store and diffs trees. Git is the
//      right content-addressed store on a desktop; it is not available (and
//      would be far too heavy) inside an iOS app container.
//    • what IS worth porting is the SHAPE: content-addressed blobs keyed by
//      SHA-256, a small self-describing manifest per snapshot, a restore that
//      puts back "the file as it was" and DELETES the ones that did not exist,
//      and a retention sweep with caps. All of that is plain filesystem work.
//
//  Why this lives in the app group's private side rather than under
//  `minisAppGroupRoot`: that root is FileProvider-visible ("On My iPhone →
//  Minis") and is documented as user-facing only. A snapshot is a private copy
//  of the user's own working files — the same reason `mcp-servers` lives under
//  `minisConfigRoot` — so it sits next to it, inside MinisConfig.
//
//  Two rules the whole file obeys:
//    1. A snapshot failure must NEVER fail the agent's write. Every entry
//       point is non-throwing from the caller's point of view and logs instead.
//    2. No file IO on the main actor. Everything that touches a user file goes
//       through `FileToolIO.run` (off-main queue + timeout + iCloud
//       coordination), the same machinery file_write / file_edit use —
//       [T-filetool-io-offmain] for why that is not optional.
//

import CryptoKit
import Foundation

private let snapshotLogger = AppLogger(category: "Snapshot")

// MARK: - Layout

/// Pure path computation for the snapshot tree.
///
/// Deliberately a plain file-scope enum rather than statics on the
/// `@MainActor` manager: the blob IO runs inside `FileToolIO.run`'s
/// `@Sendable` closure, i.e. OFF the main actor, and a MainActor-isolated
/// static would not be reachable from there. Nothing here holds state, so it
/// is safe to call from any thread.
///
///   <snapshots>/                      = SnapshotLayout.root
///     <sessionId>/
///       <snapshotId>/manifest.json    = SnapshotLayout.manifestURL
///       blobs/<2 hex>/<sha256>        = SnapshotLayout.blobURL
///
/// The blob pool is per-session and SHARED across that session's snapshots:
/// content is addressed by its hash, so two snapshots of an unchanged file cost
/// one copy. `SnapshotManager.prune` deletes a manifest and then sweeps the
/// pool for blobs no surviving manifest references.
enum SnapshotLayout {

    /// Computed once: the app-group container path is stable for the process
    /// lifetime, and `minisConfigRoot` creates its directory on every read —
    /// a handful of `mkdir` syscalls per captured file is waste.
    private static let cachedRoot: URL = AIChatViewModel.minisConfigRoot
        .appendingPathComponent("snapshots", isDirectory: true)

    static var root: URL { cachedRoot }

    static func sessionDir(_ sessionId: String) -> URL {
        root.appendingPathComponent(sessionId, isDirectory: true)
    }

    static func snapshotDir(sessionId: String, snapshotId: String) -> URL {
        sessionDir(sessionId).appendingPathComponent(snapshotId, isDirectory: true)
    }

    /// The one manifest of a snapshot. Reading it is all a caller needs to
    /// know what was captured; the file list is self-describing.
    static func manifestURL(sessionId: String, snapshotId: String) -> URL {
        snapshotDir(sessionId: sessionId, snapshotId: snapshotId)
            .appendingPathComponent("manifest.json")
    }

    /// Two-level fan-out (`blobs/ab/abcdef…`) so no single directory grows
    /// large enough for FileManager to slow down — the same rule
    /// `BackupBlobStore` uses for package blobs.
    static func blobURL(sessionDir: URL, sha256: String) -> URL {
        sessionDir
            .appendingPathComponent("blobs", isDirectory: true)
            .appendingPathComponent(String(sha256.prefix(2)), isDirectory: true)
            .appendingPathComponent(sha256)
    }
}

// MARK: - Model

/// One file's pre-write state, as recorded in a manifest.
struct SnapshotFileEntry: Codable, Sendable {
    /// The Linux path the agent wrote to (what the manifest reports and what a
    /// revert resolves against).
    let path: String
    /// Host filesystem path at capture time. Kept so a manifest stays
    /// interpretable after the fact and so a caller with no resolver can still
    /// fall back to it.
    let hostPath: String
    /// False = the file did not exist when it was captured. A revert then
    /// DELETES the file rather than restoring content, which is what makes
    /// "the agent created this file" undoable.
    let existed: Bool
    /// SHA-256 hex of the captured bytes, and the blob's name in the pool.
    /// nil when nothing was stored (file missing, or over the size cap).
    let blob: String?
    let byteSize: Int64
    /// Why `blob` is nil, in words, for the revert report.
    let note: String?

    /// Read back leniently: a field added in a later build must not make an
    /// older manifest unreadable (Swift's synthesized decoder throws
    /// `keyNotFound` for a missing key even when the property has a default,
    /// which would take the whole session's history with it).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        hostPath = try c.decodeIfPresent(String.self, forKey: .hostPath) ?? ""
        existed = try c.decodeIfPresent(Bool.self, forKey: .existed) ?? false
        blob = try c.decodeIfPresent(String.self, forKey: .blob)
        byteSize = try c.decodeIfPresent(Int64.self, forKey: .byteSize) ?? 0
        note = try c.decodeIfPresent(String.self, forKey: .note)
    }

    init(path: String, hostPath: String, existed: Bool, blob: String?,
         byteSize: Int64, note: String? = nil) {
        self.path = path
        self.hostPath = hostPath
        self.existed = existed
        self.blob = blob
        self.byteSize = byteSize
        self.note = note
    }
}

/// One snapshot: everything needed to describe, list and verify it without
/// opening a blob.
struct SnapshotManifest: Codable, Identifiable, Sendable {
    /// Bumped when the on-disk shape changes. A manifest whose schema is newer
    /// than this build's is reported, not silently mis-read.
    static let schema = 1

    let schema: Int
    let id: String
    let createdAt: Date
    let sessionId: String
    /// The tool that triggered the capture ("file_write", "file_edit", …).
    let sourceTool: String
    /// Sum of the captured bytes (what the snapshot actually costs on disk,
    /// modulo dedup).
    let totalBytes: Int64
    let files: [SnapshotFileEntry]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // `Self.schema`, not a fresh literal: a manifest written by a NEWER
        // build must decode to that newer number so `readManifest` can refuse
        // it, rather than silently passing as schema 1.
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? Self.schema
        id = try c.decode(String.self, forKey: .id)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? "unknown"
        sourceTool = try c.decodeIfPresent(String.self, forKey: .sourceTool) ?? "unknown"
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes) ?? 0
        files = try c.decodeIfPresent([SnapshotFileEntry].self, forKey: .files) ?? []
    }

    init(id: String, createdAt: Date, sessionId: String, sourceTool: String,
         totalBytes: Int64, files: [SnapshotFileEntry]) {
        self.schema = SnapshotManifest.schema
        self.id = id
        self.createdAt = createdAt
        self.sessionId = sessionId
        self.sourceTool = sourceTool
        self.totalBytes = totalBytes
        self.files = files
    }

    /// True when at least one file could actually be restored or deleted.
    var isRevertable: Bool { !files.isEmpty }

    /// One-line description for a list row.
    var summary: String {
        let names = files.map { ($0.path as NSString).lastPathComponent }
        let joined = names.count <= 3 ? names.joined(separator: ", ")
            : "\(names.prefix(3).joined(separator: ", ")) +\(names.count - 3)"
        return "\(sourceTool) · \(files.count) file(s) · \(joined)"
    }
}

/// A list row: the manifest without its file list, so listing a session never
/// reads a blob.
struct SnapshotSummary: Identifiable, Sendable {
    let id: String
    let createdAt: Date
    let sessionId: String
    let sourceTool: String
    let fileCount: Int
    let totalBytes: Int64
    /// The Linux paths this snapshot would touch, for the confirm sheet.
    let paths: [String]

    init(_ manifest: SnapshotManifest) {
        id = manifest.id
        createdAt = manifest.createdAt
        sessionId = manifest.sessionId
        sourceTool = manifest.sourceTool
        fileCount = manifest.files.count
        totalBytes = manifest.totalBytes
        paths = manifest.files.map(\.path)
    }
}

/// A file the caller has ALREADY resolved to a host URL.
///
/// Capture takes resolved URLs on purpose: the write paths in
/// `AIChatViewModel+FileTools.swift` resolve a Linux path through the mount
/// table (`ISHExecutionCoordinator.hostURL(for:)`) with write-specific rules,
/// and duplicating that logic here would eventually disagree with it.
struct SnapshotTarget: Sendable {
    let linuxPath: String
    let hostURL: URL

    init(linuxPath: String, hostURL: URL) {
        self.linuxPath = linuxPath
        self.hostURL = hostURL
    }
}

/// Resolves a Linux path to a host URL, e.g. `AIChatViewModel`'s
/// `resolvePathForDirectRead`. Optional at every call site; when it is nil the
/// path recorded in the manifest is used.
typealias HostResolver = @MainActor @Sendable (String) async -> URL?

enum FileRevertOutcome: String, Sendable {
    /// Content was put back and verified byte-for-byte.
    case restored
    /// The file did not exist before the change, so it was removed.
    case deleted
    /// Already in the wanted state (nothing to do).
    case alreadyAbsent
    /// Not touched. `detail` says why.
    case failed
}

/// Per-file result of a revert, for the "restored N / deleted M / failed K"
/// report the task calls for.
struct FileRevertResult: Sendable {
    let path: String
    let outcome: FileRevertOutcome
    let byteSize: Int64
    let detail: String?

    var isError: Bool { outcome == .failed }
}

/// The whole outcome of one revert.
struct RevertReport: Sendable {
    let snapshotId: String
    let results: [FileRevertResult]

    var restored: [FileRevertResult] { results.filter { $0.outcome == .restored } }
    var deleted: [FileRevertResult] { results.filter { $0.outcome == .deleted } }
    var skipped: [FileRevertResult] { results.filter { $0.outcome == .alreadyAbsent } }
    var failed: [FileRevertResult] { results.filter { $0.outcome == .failed } }

    /// True when nothing failed. "Nothing to do" counts as success.
    var succeeded: Bool { failed.isEmpty }

    /// The one-line version, for a tool result or an alert.
    var summary: String {
        var parts: [String] = []
        if !restored.isEmpty { parts.append("restored \(restored.count)") }
        if !deleted.isEmpty { parts.append("deleted \(deleted.count)") }
        if !skipped.isEmpty { parts.append("\(skipped.count) already absent") }
        if !failed.isEmpty { parts.append("failed \(failed.count)") }
        if parts.isEmpty { parts.append("nothing to do") }
        return "Revert \(snapshotId): " + parts.joined(separator: ", ") + "."
    }

    /// The long version: one line per file, failures with their reason.
    var detail: String {
        guard !results.isEmpty else { return "Snapshot \(snapshotId) covers no files." }
        return results.map { r -> String in
            switch r.outcome {
            case .restored:       return "restored \(r.path) (\(r.byteSize) bytes)"
            case .deleted:        return "deleted \(r.path)"
            case .alreadyAbsent:  return "\(r.path) — already absent"
            case .failed:         return "FAILED \(r.path): \(r.detail ?? "unknown reason")"
            }
        }.joined(separator: "\n")
    }
}

// MARK: - Manager

@MainActor
final class SnapshotManager {

    static let shared = SnapshotManager()

    private init() {}

    // MARK: Limits
    //
    // Conservative on purpose: this is phone storage, and a snapshot only ever
    // has to cover the files the agent is about to touch. opencode has no
    // equivalent cap because it stores git objects on a desktop disk.

    /// Per-file snapshot ceiling. Same number `FileToolIO` uses for file_edit
    /// (`maxEditBytes`): files bigger than that are not something the agent
    /// edits by hand anyway, and a single 400 MB media file must never be
    /// copied just to be undoable.
    ///
    /// `nonisolated` because the capture helpers that read it run inside
    /// `FileToolIO.run`'s `@Sendable` closure, i.e. off the main actor; a
    /// plain static of a `@MainActor` type is not reachable from there.
    nonisolated static let maxCapturedFileBytes: Int64 = 8 * 1024 * 1024

    /// Ceiling for the whole capture of one write. A snapshot is best-effort:
    /// if it cannot be taken in this long the write still goes ahead without
    /// one. Deliberately far SHORTER than `FileToolIO.ioTimeout` — that 45s
    /// budget is right for the write itself, and far too long to hold a turn
    /// for something that is only insurance.
    nonisolated static let captureTimeout: TimeInterval = 10

    /// Snapshots kept per session, newest-first eviction beyond this.
    nonisolated static let maxSnapshotsPerSession = 20

    /// Age after which a snapshot is swept (opencode's `file-retention`
    /// default; the sweep here is age AND count AND bytes).
    nonisolated static let retentionDays = 7

    /// Total snapshot bytes for one session.
    nonisolated static let maxSessionBytes: Int64 = 64 * 1024 * 1024

    /// Total snapshot bytes across every session — the number that actually
    /// decides how much of the device this feature can cost.
    nonisolated static let maxTotalBytes: Int64 = 256 * 1024 * 1024

    /// Time-prefixed so a directory listing is already chronological (the
    /// retention sweep and "newest first" both rely on it) and unique enough
    /// that two captures in the same millisecond cannot collide.
    private static let idFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss-SSSS"
        return f
    }()

    // MARK: - Paths

    nonisolated static var root: URL { SnapshotLayout.root }

    nonisolated static func sessionDir(_ sessionId: String) -> URL {
        SnapshotLayout.sessionDir(sessionId)
    }

    // MARK: - Capture

    /// Save the CURRENT content of `targets` before something overwrites them.
    ///
    /// Called immediately before a write, never after: this is the only moment
    /// the pre-change bytes still exist. Returns the new snapshot's id, or nil
    /// when nothing was captured — a nil is never a failure of the write.
    ///
    /// A file that does not exist yet is recorded as `existed: false`, so a
    /// revert DELETES it; that is what makes "the agent created this file"
    /// undoable rather than merely restorable.
    @discardableResult
    func capture(sourceTool: String, sessionId: String?, targets: [SnapshotTarget]) -> String? {
        guard !targets.isEmpty else { return nil }

        // One path per manifest entry. A repeated path in one batch would
        // apply twice on a revert, and the second entry would describe a state
        // that no longer exists.
        var unique: [String: SnapshotTarget] = [:]
        for target in targets where !target.linuxPath.isEmpty && !target.linuxPath.contains("..") {
            if unique[target.linuxPath] == nil { unique[target.linuxPath] = target }
        }
        guard !unique.isEmpty else { return nil }

        let sid = sessionId ?? "unknown"
        let refs = unique.values.sorted { $0.linuxPath < $1.linuxPath }
        let snapshotId = Self.newSnapshotID()

        let sessionDir = SnapshotLayout.sessionDir(sid)
        let files: [SnapshotFileEntry]
        do {
            try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            files = try await FileToolIO.run(
                "Capturing snapshot for \(sourceTool)",
                timeout: Self.captureTimeout,
                writes: false
            ) { cancellation in
                try refs.map { try Self.captureOne($0, sessionDir: sessionDir, cancellation: cancellation) }
            }
        } catch {
            // The ONE rule of this file: a failed snapshot must not fail the
            // agent's write. Log it and let the caller carry on.
            snapshotLogger.warning(
                "[Snapshot] capture skipped (\(sourceTool), \(refs.count) file(s)): \(error.localizedDescription)")
            return nil
        }

        guard !files.isEmpty else { return nil }

        let manifest = SnapshotManifest(
            id: snapshotId,
            createdAt: Self.idFormatter.date(for: snapshotId) ?? Date(),
            sessionId: sid,
            sourceTool: sourceTool,
            totalBytes: files.reduce(0) { $0 + ($1.blob == nil ? 0 : $1.byteSize) },
            files: files)

        // Blobs first, manifest last: a crash in between leaves unreferenced
        // blobs (which prune sweeps) rather than a manifest pointing at bytes
        // that were never written. The manifest is our own small file in the
        // app group container — not iCloud, not a user file — so a plain
        // atomic write here does not need FileToolIO.
        do {
            let url = SnapshotLayout.manifestURL(sessionId: sid, snapshotId: snapshotId)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(manifest).write(to: url, options: .atomic)
        } catch {
            snapshotLogger.warning("[Snapshot] couldn't write manifest \(snapshotId): \(error.localizedDescription)")
            return nil
        }

        snapshotLogger.info(
            "[Snapshot] captured \(snapshotId) for \(sourceTool): \(files.count) file(s), \(manifest.totalBytes) byte(s)")

        // Housekeeping after every capture, so the caps are enforced by the
        // thing that grows the store rather than by a background job the OS
        // may never run.
        prune(sessionId: sid)

        return snapshotId
    }

    /// Snapshot id for one moment: `yyyyMMdd-HHmmss-SSSS-<8 hex>`.
    private static func newSnapshotID() -> String {
        let stamp = idFormatter.string(from: Date())
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        return "\(stamp)-\(suffix)"
    }

    /// Capture one file's current content into the session's blob pool.
    ///
    /// `nonisolated` because it runs inside `FileToolIO.run`'s `@Sendable`
    /// closure; it touches no manager state.
    private nonisolated static func captureOne(
        _ target: SnapshotTarget, sessionDir: URL, cancellation: FileToolIO.Cancellation
    ) throws -> SnapshotFileEntry {
        let fm = FileManager.default
        let entryPath = target.hostURL.path

        // Does it exist, and how big is it? Read through FileToolIO so an
        // iCloud / File Provider item is downloaded and coordinated rather
        // than blocking on the provider ([T-filetool-io-offmain]).
        guard fm.fileExists(atPath: entryPath) else {
            return SnapshotFileEntry(
                path: target.linuxPath, hostPath: entryPath, existed: false,
                blob: nil, byteSize: 0,
                note: "did not exist — a revert will delete the file")
        }

        let size = (try? fm.attributesOfItem(atPath: entryPath)[.size] as? Int64) ?? 0
        if size > maxCapturedFileBytes {
            return SnapshotFileEntry(
                path: target.linuxPath, hostPath: entryPath, existed: true,
                blob: nil, byteSize: size,
                note: "\(size) bytes, over the \(maxCapturedFileBytes)-byte snapshot cap — not captured")
        }

        let data: Data
        do { data = try FileToolIO.readData(target.hostURL, cancellation: cancellation) }
        catch {
            // One unreadable file must not sink the other captures in the same
            // batch, so it is recorded as "not captured" with the reason.
            return SnapshotFileEntry(
                path: target.linuxPath, hostPath: entryPath, existed: true,
                blob: nil, byteSize: size,
                note: "could not be read: \(error.localizedDescription)")
        }

        let sha = Self.sha256Hex(data)
        let blobURL = SnapshotLayout.blobURL(sessionDir: sessionDir, sha256: sha)

        // Content-addressed: an identical blob is already the right bytes, so
        // an existing file is left alone (that is the dedup).
        if !fm.fileExists(atPath: blobURL.path) {
            do {
                try fm.createDirectory(at: blobURL.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try data.write(to: blobURL, options: .atomic)
            } catch {
                return SnapshotFileEntry(
                    path: target.linuxPath, hostPath: entryPath, existed: true,
                    blob: nil, byteSize: Int64(data.count),
                    note: "could not be stored: \(error.localizedDescription)")
            }
        }

        return SnapshotFileEntry(
            path: target.linuxPath, hostPath: entryPath, existed: true,
            blob: sha, byteSize: Int64(data.count))
    }

    // MARK: - Reading

    /// Decode one manifest, or nil when it is missing or unreadable.
    ///
    /// A manifest from a FUTURE schema is refused rather than read as if it
    /// were this build's — a downgrade that silently mis-restores is worse
    /// than a snapshot that reports itself unusable.
    nonisolated static func readManifest(sessionId: String, snapshotId: String) -> SnapshotManifest? {
        let url = SnapshotLayout.manifestURL(sessionId: sessionId, snapshotId: snapshotId)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifest = try? decoder.decode(SnapshotManifest.self, from: data) else { return nil }
        guard manifest.schema <= SnapshotManifest.schema else { return nil }
        return manifest
    }

    /// Every manifest of a session, newest first.
    nonisolated static func manifests(sessionId: String) -> [SnapshotManifest] {
        let dir = SnapshotLayout.sessionDir(sessionId)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [SnapshotManifest] = []
        for name in names where name != "blobs" {
            if let m = readManifest(sessionId: sessionId, snapshotId: name) { out.append(m) }
        }
        return out.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
    }

    /// A session's snapshots as list rows, newest first. Reads manifests only —
    /// never a blob — so it is cheap enough for a `.task` on a sheet.
    func snapshots(for sessionId: String) -> [SnapshotSummary] {
        Self.manifests(sessionId: sessionId).map(SnapshotSummary.init)
    }

    func manifest(sessionId: String, snapshotId: String) -> SnapshotManifest? {
        Self.readManifest(sessionId: sessionId, snapshotId: snapshotId)
    }

    /// The newest snapshot of this session that covers `path`.
    ///
    /// The bridge between "this file_write card" and "undo it": the tool card
    /// knows the path and the session, nothing else, so the mapping is looked
    /// up here rather than carried through the chat model.
    func latestSnapshot(sessionId: String, touching path: String) -> SnapshotSummary? {
        for manifest in Self.manifests(sessionId: sessionId) {
            if manifest.files.contains(where: { $0.path == path }) {
                return SnapshotSummary(manifest)
            }
        }
        return nil
    }
}

// MARK: - Revert + Retention

/// A manifest entry paired with the host URL its content goes back to.
///
/// Resolved before any disk work: the resolver belongs to the caller's actor
/// (`@MainActor`, may await), while the pool IO below runs off it.
struct ResolvedSnapshotTarget: Sendable {
    let entry: SnapshotFileEntry
    let url: URL
}

extension SnapshotManager {

    // MARK: - Revert

    /// Put every file of a snapshot back the way it was.
    ///
    /// A file that did not exist when the snapshot was taken is DELETED, so
    /// reverting a snapshot taken before "the agent created this file" removes
    /// the file rather than leaving a hollow version of it. Anything the
    /// snapshot does not cover is left untouched — a revert is the snapshot, not
    /// "undo the last turn".
    ///
    /// Idempotent: writing the same bytes twice yields the same file, so a
    /// revert that was interrupted can simply be run again (which is what the
    /// timeout message tells the user).
    func revert(to snapshotId: String, sessionId: String,
                resolve: HostResolver? = nil) async -> RevertReport {
        guard let manifest = Self.readManifest(sessionId: sessionId, snapshotId: snapshotId) else {
            return RevertReport(snapshotId: snapshotId, results: [
                FileRevertResult(
                    path: "", outcome: .failed, byteSize: 0,
                    detail: "snapshot \(snapshotId) was not found for this session (it may have aged out of the snapshot store)")
            ])
        }

        var resolved: [ResolvedSnapshotTarget] = []
        var unresolvable: [FileRevertResult] = []
        for entry in manifest.files {
            let url: URL?
            if let resolve {
                url = await resolve(entry.path)
            } else {
                url = URL(fileURLWithPath: entry.hostPath)
            }
            if let url, !url.path.isEmpty {
                resolved.append(ResolvedSnapshotTarget(entry: entry, url: url))
            } else {
                unresolvable.append(FileRevertResult(
                    path: entry.path, outcome: .failed, byteSize: entry.byteSize,
                    detail: "no host path could be resolved for this file"))
            }
        }

        guard !resolved.isEmpty else {
            return RevertReport(snapshotId: snapshotId, results: unresolvable)
        }

        let results: [FileRevertResult]
        do {
            results = try await FileToolIO.run(
                "Reverting to snapshot \(snapshotId)",
                timeout: FileToolIO.ioTimeout,
                writes: true,
                url: resolved.first?.url
            ) { cancellation in
                resolved.map { Self.revertOne($0, sessionId: sessionId, cancellation: cancellation) }
            }
        } catch {
            // A timeout means SOME of the files may already be restored. The
            // report says so rather than pretending nothing happened, because
            // the correct next action is to run the same revert again.
            snapshotLogger.error("[Snapshot] revert \(snapshotId) interrupted: \(error.localizedDescription)")
            let partial = resolved.map {
                FileRevertResult(
                    path: $0.entry.path, outcome: .failed, byteSize: $0.entry.byteSize,
                    detail: "the revert was interrupted before this file was finished (\(error.localizedDescription)). Run the same revert again — it is idempotent.")
            }
            return RevertReport(snapshotId: snapshotId, results: partial + unresolvable)
        }

        let report = RevertReport(snapshotId: snapshotId, results: results + unresolvable)
        if report.failed.isEmpty {
            snapshotLogger.info("[Snapshot] \(report.summary)")
        } else {
            snapshotLogger.warning("[Snapshot] \(report.summary)\n\(report.detail)")
        }
        return report
    }

    /// One file back to its captured state.
    ///
    /// `nonisolated`: it runs inside `FileToolIO.run`'s `@Sendable` closure and
    /// touches no manager state.
    private nonisolated static func revertOne(
        _ target: ResolvedSnapshotTarget, sessionId: String, cancellation: FileToolIO.Cancellation
    ) -> FileRevertResult {
        let entry = target.entry
        let fm = FileManager.default

        // The file did not exist before the change: the revert is a deletion.
        if !entry.existed {
            guard fm.fileExists(atPath: target.url.path) else {
                return FileRevertResult(path: entry.path, outcome: .alreadyAbsent, byteSize: 0, detail: nil)
            }
            do {
                try fm.removeItem(at: target.url)
                return FileRevertResult(path: entry.path, outcome: .deleted, byteSize: 0,
                                        detail: "did not exist before the change")
            } catch {
                return FileRevertResult(path: entry.path, outcome: .failed, byteSize: 0,
                                        detail: "could not delete it: \(error.localizedDescription)")
            }
        }

        // Existed, but nothing was captured (too large, or unreadable at the
        // time). Say so instead of silently leaving the file as it is now.
        guard let sha = entry.blob else {
            return FileRevertResult(path: entry.path, outcome: .failed, byteSize: entry.byteSize,
                                    detail: entry.note ?? "no content was captured for this file")
        }

        let blobURL = SnapshotLayout.blobURL(
            sessionDir: SnapshotLayout.sessionDir(sessionId), sha256: sha)
        guard fm.fileExists(atPath: blobURL.path) else {
            return FileRevertResult(path: entry.path, outcome: .failed, byteSize: entry.byteSize,
                                    detail: "the captured blob is missing from the snapshot store")
        }

        let data: Data
        do { data = try Data(contentsOf: blobURL) }
        catch {
            return FileRevertResult(path: entry.path, outcome: .failed, byteSize: entry.byteSize,
                                    detail: "the captured blob could not be read: \(error.localizedDescription)")
        }

        // Trust the name only after the bytes match it: this is the content-
        // addressed contract, and it is also how a truncated store is caught
        // instead of written over the user's file.
        let actual = Self.sha256Hex(data)
        guard actual == sha else {
            return FileRevertResult(path: entry.path, outcome: .failed, byteSize: entry.byteSize,
                                    detail: "the captured blob no longer matches its hash (expected \(sha), got \(actual))")
        }

        // Through FileToolIO, exactly like file_write: coordinates an iCloud
        // target and creates the parent directory if it is missing.
        do {
            try FileToolIO.writeData(data, to: target.url, append: false, createDirs: true,
                                     cancellation: cancellation)
        } catch {
            return FileRevertResult(path: entry.path, outcome: .failed, byteSize: entry.byteSize,
                                    detail: "could not write it back: \(error.localizedDescription)")
        }

        // Read it back and hash it. A report that claims a file was restored
        // without checking has cost users more than once.
        do {
            let written = try FileToolIO.readData(target.url, cancellation: cancellation)
            guard Self.sha256Hex(written) == sha else {
                return FileRevertResult(path: entry.path, outcome: .failed, byteSize: Int64(written.count),
                                        detail: "the file on disk does not match the snapshot after writing")
            }
            return FileRevertResult(path: entry.path, outcome: .restored, byteSize: Int64(written.count),
                                    detail: nil)
        } catch {
            return FileRevertResult(path: entry.path, outcome: .failed, byteSize: entry.byteSize,
                                    detail: "written, but it could not be read back to verify: \(error.localizedDescription)")
        }
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Retention
    //
    // opencode's file-retention.ts sweeps by mtime alone. Three dimensions are
    // needed here, because the store is bounded by a phone's free space rather
    // than by a policy the user set: age, count, and bytes. The sweep runs at
    // the end of every capture, so the caps are enforced by the thing that
    // grows the store — there is no background job to forget to schedule.

    /// Enforce this session's caps and drop the blobs nothing references.
    func prune(sessionId: String) {
        let fm = FileManager.default
        let dir = SnapshotLayout.sessionDir(sessionId)
        let manifests = Self.manifests(sessionId: sessionId)
        guard !manifests.isEmpty else { return }

        let cutoff = Date().addingTimeInterval(-TimeInterval(Self.retentionDays * 24 * 60 * 60))
        var keep = Set<String>()
        var keptBytes: Int64 = 0
        for manifest in manifests {
            guard manifest.createdAt >= cutoff else { continue }                       // too old
            guard keep.count < Self.maxSnapshotsPerSession else { continue }            // too many
            guard keptBytes + manifest.totalBytes <= Self.maxSessionBytes else { continue } // too big
            keep.insert(manifest.id)
            keptBytes += manifest.totalBytes
        }

        // A snapshot directory whose manifest cannot be read is dead weight:
        // it can never be reverted, so it goes with the rest.
        var removed = 0
        if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
            for name in names where name != "blobs" && !keep.contains(name) {
                do {
                    try fm.removeItem(at: dir.appendingPathComponent(name))
                    removed += 1
                } catch {
                    snapshotLogger.warning("[Snapshot] couldn't remove \(name): \(error.localizedDescription)")
                }
            }
        }

        Self.sweepBlobs(sessionId: sessionId, referencedBy: keep)

        if let left = try? fm.contentsOfDirectory(atPath: dir.path), left.isEmpty {
            try? fm.removeItem(at: dir)
        }
        if removed > 0 {
            snapshotLogger.info("[Snapshot] pruned \(removed) snapshot(s) from session \(sessionId), \(keptBytes) byte(s) kept")
        }
    }

    /// Remove blobs no surviving manifest references, then the empty fan-out
    /// directories they sat in.
    ///
    /// Content addressing means the same blob can back several snapshots, so a
    /// blob may only be deleted once EVERYTHING pointing at it is gone — this
    /// recomputes that set from the manifests that survived the sweep above
    /// rather than tracking a reference count that a crash could leave wrong.
    private static func sweepBlobs(sessionId: String, referencedBy keep: Set<String>) {
        let fm = FileManager.default
        let blobsDir = SnapshotLayout.sessionDir(sessionId)
            .appendingPathComponent("blobs", isDirectory: true)
        guard fm.fileExists(atPath: blobsDir.path) else { return }

        var referenced = Set<String>()
        for id in keep {
            guard let manifest = readManifest(sessionId: sessionId, snapshotId: id) else { continue }
            for file in manifest.files {
                if let sha = file.blob { referenced.insert(sha) }
            }
        }

        var removed = 0
        for shard in (try? fm.contentsOfDirectory(at: blobsDir, includingPropertiesForKeys: nil)) ?? [] {
            for blob in (try? fm.contentsOfDirectory(at: shard, includingPropertiesForKeys: nil)) ?? [] {
                if referenced.contains(blob.lastPathComponent) { continue }
                // A blob that cannot be removed is only wasted space; it never
                // invalidates a manifest.
                do { try fm.removeItem(at: blob); removed += 1 } catch {}
            }
            if let left = try? fm.contentsOfDirectory(atPath: shard.path), left.isEmpty {
                try? fm.removeItem(at: shard)
            }
        }
        if let left = try? fm.contentsOfDirectory(atPath: blobsDir.path), left.isEmpty {
            try? fm.removeItem(at: blobsDir)
        }
        if removed > 0 {
            snapshotLogger.info("[Snapshot] swept \(removed) unreferenced blob(s) in session \(sessionId)")
        }
    }

    /// Every session's caps, then the device-wide one.
    ///
    /// The global cap is enforced by dropping whole sessions, least-recently
    /// written first: per-session pruning cannot always free enough (a session
    /// that has hit none of its own caps still costs disk), and the alternative
    /// to dropping somebody's snapshots is filling the device.
    func pruneAllSessions() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: SnapshotLayout.root.path) else { return }
        for name in names {
            prune(sessionId: name)
        }

        var total: Int64 = 0
        var sizes: [(sessionId: String, bytes: Int64, newest: Date)] = []
        for name in names {
            let bytes = Self.directorySize(SnapshotLayout.sessionDir(name))
            let newest = Self.manifests(sessionId: name).first?.createdAt ?? .distantPast
            sizes.append((sessionId: name, bytes: bytes, newest: newest))
            total += bytes
        }
        guard total > Self.maxTotalBytes else { return }

        for entry in sizes.sorted(by: { $0.newest < $1.newest }) {
            guard total > Self.maxTotalBytes else { break }
            do {
                try fm.removeItem(at: SnapshotLayout.sessionDir(entry.sessionId))
                total -= entry.bytes
                snapshotLogger.info(
                    "[Snapshot] device-wide cap: dropped session \(entry.sessionId) (\(entry.bytes) bytes) to fit \(Self.maxTotalBytes)")
            } catch {
                snapshotLogger.warning("[Snapshot] couldn't drop session \(entry.sessionId): \(error.localizedDescription)")
            }
        }
    }

    /// Recursive size of a directory (same shape as ChatStore's helper).
    nonisolated static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}
