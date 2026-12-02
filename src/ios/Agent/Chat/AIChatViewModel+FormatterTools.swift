//
//  AIChatViewModel+FormatterTools.swift
//  Minis
//
//  [feat-opencode-import] Best-effort post-write formatting — opencode's
//  `formatter.ts` reduced to what a phone can actually honour.
//
//  Why the reduction, stated plainly: opencode runs prettier / black /
//  swift-format because a desktop has node and a toolchain. The iSH Alpine
//  sandbox here ships python3 and busybox and nothing else unless the user
//  installs it, so a table of "the formatters we wish existed" would be a
//  lie. What ships instead:
//
//   - ONE built-in that genuinely works with what is already in the rootfs:
//     JSON, via `python3 -m json.tool` (stdin → stdout).
//   - User overrides through environment variables, so anyone who does
//     `apk add nodejs npm && npm i -g prettier` gets prettier for their
//     `.ts` files without a code change: `MINIS_FORMAT_TS`.
//
//  The rules that make this safe to put in the write path:
//   - EVERY failure is a silent no-op that only logs. A formatter that is
//     missing, slow, or unhappy must never turn a successful write into a
//     failed tool call — the file is already correct on disk at that point.
//   - Nothing is written back unless the formatted output is verified
//     first. For JSON that is a real re-parse; for a user-supplied command it
//     is a size sanity check plus "did it change anything at all".
//   - Skipped for anything over 512 KB, so a huge file cannot turn one write
//     into a 30-second hang.
//   - Skips paths under /var/minis/mounts/ (the real external folder): writing
//     back there is the user's own library, and an automatic reformat of their
//     vault is not ours to do.
//

import Foundation

private let formatterLogger = AppLogger(category: "FileFormat")

/// Commands that read stdin and write stdout, per file extension.
///
/// The command is run as `<cmd> < <path>` and its stdout captured — not
/// `-i`/`--in-place`, and not `> <path>`. Both of those replace the file
/// inode, which breaks iCloud file coordination on mounted folders. Capturing
/// the text and writing it back through the same path as the original write
/// keeps coordination intact.
enum FileFormatter {
    /// python3 is in the rootfs, and `json.tool` with no arguments reads stdin
    /// and writes stdout. This is the only built-in for that reason.
    static let builtins: [String: String] = [
        "json": "python3 -m json.tool"
    ]

    /// Above this, no formatting. Keeps one write from becoming a long hang on
    /// a big generated file.
    static let maxBytes = 512 * 1024

    /// Skip mounted external folders entirely — see the header.
    static let skipPrefix = "/var/minis/mounts/"

    /// The command for a path, or nil when this path is not ours to format.
    ///
    /// A user override wins over the built-in, so `MINIS_FORMAT_JSON` can
    /// replace the python default and `MINIS_FORMAT_TS` can add prettier.
    static func command(for path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        let overrideName = "MINIS_FORMAT_\(ext.uppercased())"
        if let override = EnvVarStore.loadValueSync(forKey: overrideName)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return builtins[ext]
    }
}

extension AIChatViewModel {

    /// Format `hostURL` if there is a formatter for its extension and the
    /// result verifies. Returns a short note for the tool result when the file
    /// actually changed, nil otherwise (including every failure).
    ///
    /// Called after a successful write; the write has already happened, so the
    /// worst case here is "the file stays as the model wrote it".
    func formatAfterWrite(hostURL: URL, path: String, contentSize: Int) async -> String? {
        // A read-only or non-local target, a huge file, or an unmounted path —
        // all just skip.
        guard !path.hasPrefix(FileFormatter.skipPrefix) else { return nil }
        guard contentSize <= FileFormatter.maxBytes else { return nil }
        guard let command = FileFormatter.command(for: path) else { return nil }

        let shellCommand = "\(command) < '\(path)'"
        let result: CommandResult
        do {
            result = try await executeCommand(shellCommand, timeout: 30) { _ in }
        } catch {
            formatterLogger.info("[format] \(path) skipped (\(command) unavailable): \(error.localizedDescription)")
            return nil
        }

        // exit 127 = command not found. Anything non-zero means the formatter
        // did not produce a clean result, so keep what the model wrote.
        guard result.exitCode == 0 else { return nil }
        let formatted = result.output
        guard !formatted.isEmpty else { return nil }

        let ext = (path as NSString).pathExtension.lowercased()
        var candidate = Data(formatted.utf8)
        // Verify before overwriting. For JSON, re-parse: a truncated or
        // mangled JSON body is exactly the corruption a naive formatter would
        // introduce, and it must never reach the user's file.
        if ext == "json", FileFormatter.builtins[ext] != nil {
            guard (try? JSONSerialization.jsonObject(with: candidate)) != nil else {
                formatterLogger.warning("[format] \(path) produced unparseable JSON — keeping original")
                return nil
            }
        }
        // For anything else, the bar is lower but not absent: the result has to
        // be smaller than the payload the shell could have mixed in with
        // diagnostics (the executor folds stderr into stdout).
        guard candidate.count < FileFormatter.maxBytes else {
            formatterLogger.warning("[format] \(path) expanded past the size cap — keeping original")
            return nil
        }

        let before = contentSize
        guard candidate.count != before else {
            // Already formatted. Nothing to write, nothing to report.
            return nil
        }

        do {
            try await FileToolIO.run("Formatting \(path)", writes: true, url: hostURL) {
                try FileToolIO.writeData(candidate, to: hostURL, append: false,
                                         createDirs: false, cancellation: $0)
            }
        } catch {
            formatterLogger.warning("[format] \(path) write-back failed — original kept: \(error)")
            return nil
        }

        formatterLogger.info("[format] \(path) via `\(command)`: \(before) → \(candidate.count) bytes")
        return "\nformatted: \(before) → \(candidate.count) bytes (`\(command)`)"
    }
}