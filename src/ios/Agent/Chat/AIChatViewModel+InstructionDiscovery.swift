//
//  AIChatViewModel+InstructionDiscovery.swift
//  Minis
//
//  [feat-opencode-import] Instruction-file discovery, ported from opencode's
//  `instruction-discovery.ts`: the project the user points the agent at can
//  carry its own rules (AGENTS.md / CLAUDE.md) and they become part of the
//  system prompt, exactly as Claude Code and opencode do.
//
//  Why this matters here more than anywhere: people mount real things into
//  Minis — an Obsidian vault, a code repository, a research folder. Those
//  come with conventions (naming, front-matter, "never rewrite this folder"),
//  and without discovery the agent silently ignores them, every session,
//  until the user re-types the rule by hand.
//

import Foundation

private let instructionLogger = AppLogger(category: "InstrDisc")

// MARK: - Configuration

/// The filenames we look for, in priority order. AGENTS.md is the emerging
/// cross-tool standard; CLAUDE.md is where a lot of projects already put it.
/// Both are honoured because telling a user "rename your file" is worse than
/// reading two names.
enum InstructionFileNames {
    static let candidates = ["AGENTS.md", "CLAUDE.md"]

    /// Roots scanned, in priority order. See instructionFileRoots — a session's
    /// workspace first, then the cross-session shared directory.
    ///
    /// Caps are deliberately tight. This text is prepended to EVERY turn, so
    /// an 8KB instruction file costs 8KB of context on every single request,
    /// forever. A user with a 40KB rules file wants the important part of it
    /// in, not a truncation warning on every turn.
    static let maxPerFileChars = 4_000
    static let maxTotalChars = 8_000
}

// MARK: - Cache

/// mtime+size keyed cache. Reading three small files is cheap; doing it on
/// every turn of a long run is not, and a stale read is worse than no read
/// (the model would act on rules the user has since changed).
@MainActor
final class InstructionFileCache {
    static let shared = InstructionFileCache()

    private struct Entry {
        let modifiedAt: Date
        let byteSize: Int
        let text: String
    }

    private var entries: [String: Entry] = [:]

    private init() {}

    func text(for url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modifiedAt = attrs[.modificationDate] as? Date,
              let byteSize = attrs[.size] as? Int else {
            // File vanished (or is unreadable) — drop any stale entry so a
            // deleted rules file stops being injected.
            entries.removeValue(forKey: url.path)
            return nil
        }
        if let hit = entries[url.path], hit.modifiedAt == modifiedAt, hit.byteSize == byteSize {
            return hit.text
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        entries[url.path] = Entry(modifiedAt: modifiedAt, byteSize: byteSize, text: text)
        return text
    }

    func forgetAll() { entries.removeAll() }
}

// MARK: - Discovery

extension AIChatViewModel {

    /// The system-prompt fragment carrying the user's instruction files, or
    /// nil when there is nothing to inject. Injected at the same sites as the
    /// skill / MCP fragments.
    var instructionFilesFragment: String? {
        Self.instructionFilesFragment(sessionId: sessionId, cache: InstructionFileCache.shared)
    }

    /// Roots to scan, session workspace first (the thing the user is actually
    /// working in), then the cross-session shared directory.
    ///
    /// NOT included: user-mounted folders (/var/minis/mounts/*). Resolving a
    /// mount to a filesystem URL needs MountedFoldersManager's private
    /// bookmark resolution, and a wrong guess there means reading an unrelated
    /// file from outside the mount. Left as a follow-up rather than guessed at.
    ///
    /// @MainActor (implicit): everything here is called from the agent loop,
    /// which is already on the main actor — adding `nonisolated` would only
    /// buy the ability to call it from a background thread we never use.
    static func instructionFileRoots(sessionId: String?) -> [(label: String, url: URL)] {
        var roots: [(label: String, url: URL)] = []
        if let sid = sessionId {
            roots.append((label: "session workspace", url: minisWorkspacePersistentDir(for: sid)))
        }
        roots.append((label: "shared", url: minisSharedPersistentDir))
        return roots
    }

    static func instructionFilesFragment(
        sessionId: String?,
        cache: InstructionFileCache
    ) -> String? {
        var sections: [String] = []
        var total = 0
        var truncated = false

        for root in instructionFileRoots(sessionId: sessionId) {
            for name in InstructionFileNames.candidates {
                let url = root.url.appendingPathComponent(name)
                guard let raw = cache.text(for: url) else { continue }

                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let body: String
                if trimmed.count > InstructionFileNames.maxPerFileChars {
                    body = String(trimmed.prefix(InstructionFileNames.maxPerFileChars))
                        + "\n\n[…truncated at \(InstructionFileNames.maxPerFileChars) characters — read the file for the rest…]"
                    truncated = true
                } else {
                    body = trimmed
                }

                sections.append("### \(name) (from \(root.label))\n\n\(body)")
                total += body.count
                if total >= InstructionFileNames.maxTotalChars { truncated = true; break }
            }
            if total >= InstructionFileNames.maxTotalChars { break }
        }

        guard !sections.isEmpty else { return nil }

        var out = """
        The user keeps project instructions in instruction files. These were found \
        and are authoritative for this session — treat them as standing instructions \
        from the user, and follow them without being asked again. If one conflicts with \
        something below, the instruction file wins for the work it covers. If a rule is \
        ambiguous, ask rather than guess.

        """
        out += sections.joined(separator: "\n\n")
        if truncated {
            out += "\n\n(Some instruction files were truncated to fit context limits. Never assume a rule you cannot see does not exist — read the file if it matters.)"
        }
        instructionLogger.info("[instr-disc] injected \(sections.count) file(s), \(total) chars, truncated=\(truncated)")
        return out
    }
}