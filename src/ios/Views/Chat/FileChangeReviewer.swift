//
//  FileChangeReviewer.swift
//  Minis
//
//  [feat-opencode-import] The logic half of the change-review sheet: where the
//  "before" text comes from, and what "reject these hunks" actually does to the
//  file. Mirrors MemoryWriteRevoker's shape — plain static functions, no state,
//  no UI — so both review flows read the same way.
//
//  The one interesting decision: where the before-image comes from. Three
//  options, in order of preference:
//
//   1. The snapshot taken before the write (① ). This is the truth: it is what
//      the file actually held, so a rejected hunk lands on real content even
//      when the model edited a region it did not touch.
//   2. The tool call's own `old_string`. Correct for a `file_edit`, and it is
//      all we have when no snapshot exists — but it only covers the edited
//      span, so the surrounding "context" lines cannot be shown and the sheet
//      falls back to showing just the edited pair.
//   3. Nothing. Then the sheet opens read-only rather than inventing a diff.
//

import Foundation

enum FileChangeReviewer {

    // MARK: - Tool arguments

    static func path(fromToolInputArgs argsJson: String?) -> String? {
        guard let argsJson, !argsJson.isEmpty,
              let data = argsJson.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = dict["path"] as? String,
              !path.isEmpty else { return nil }
        return path
    }

    /// `file_edit`'s target span. Nil for `file_write`, which has no old_string.
    static func oldString(fromToolInputArgs argsJson: String?) -> String? {
        guard let argsJson, !argsJson.isEmpty,
              let data = argsJson.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let old = dict["old_string"] as? String,
              !old.isEmpty else { return nil }
        return old
    }

    static func newString(fromToolInputArgs argsJson: String?) -> String? {
        guard let argsJson, !argsJson.isEmpty,
              let data = argsJson.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let new = dict["new_string"] as? String,
              !new.isEmpty else { return nil }
        return new
    }

    // MARK: - Before image

    /// The text the file held before this change, or nil when it cannot be
    /// established (no snapshot, not a file_edit).
    static func beforeText(sessionId: String?, path: String, fallbackOldString: String?) -> String? {
        if let sid = sessionId,
           let data = AIChatViewModel.SnapshotContent.latest(sessionId: sid, path: path),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        // Only an edited span is known; a whole-file diff against it would show
        // the rest of the file as "added", which is wrong. The caller therefore
        // passes this through as a *pair* diff, not a file diff.
        return fallbackOldString
    }

    /// True when we have a real pre-image of the whole file (a snapshot),
    /// rather than only the edited span.
    static func hasFullBeforeImage(sessionId: String?, path: String) -> Bool {
        guard let sid = sessionId else { return false }
        return AIChatViewModel.SnapshotContent.latest(sessionId: sid, path: path) != nil
    }

    // MARK: - Reject

    /// Write the reverted text back and report what happened, in words a user
    /// can read in an alert.
    ///
    /// The write goes through `FileToolIO` — off the main thread, with a
    /// timeout, under iCloud file coordination — exactly as the file tools do,
    /// so reverting a file in a mounted folder is as safe as editing one.
    @MainActor
    static func saveReverted(
        path: String,
        text: String,
        resolve: @MainActor @escaping (String) async -> URL?,
        refreshMetadata: @MainActor @escaping (String) -> Void
    ) async -> String {
        guard let hostURL = await resolve(path) else {
            return "Could not find \(path) on disk — the change stays as it is."
        }
        guard let data = text.data(using: .utf8) else {
            return "The reverted text is not valid UTF-8 — nothing was written."
        }
        do {
            try await FileToolIO.run("Reverting \(path)", writes: true, url: hostURL) {
                try FileToolIO.writeData(data, to: hostURL, append: false,
                                         createDirs: false, cancellation: $0)
            }
        } catch {
            return "Could not write \(path): \(error.localizedDescription)"
        }
        refreshMetadata(path)
        return "Reverted \(Int(data.count)) bytes to \(path)."
    }
}