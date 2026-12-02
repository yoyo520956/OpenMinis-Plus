//
//  AIChatViewModel+GitTools.swift
//  Minis
//
//  [feat-opencode-import] Lightweight port of opencode's git/VCS surface
//  (packages/core/src/git.ts + packages/core/src/vcs.ts). The original exposes
//  a rich read interface over a repository — status, diffs, history, a single
//  revision — on top of a real `git` binary. That is the part of the VCS story
//  a coding agent actually spends its turns in, and it is the only part that
//  is SAFE to hand a model unattended: everything here is a read.
//
//  Why not the full port:
//   - opencode owns the repository (it clones/refreshes it itself) and can
//     therefore safely offer mutating verbs. In Minis the repo belongs to the
//     USER — it may be their working tree, with uncommitted work — so `commit`,
//     `checkout --`, `reset --hard` and `clean -fd` are refused by default.
//   - The iOS app sandbox has no git executable at all, so every command has
//     to run in the iSH Alpine sandbox (where `apk add git` provides it) via
//     the same plumbing `shell_execute` uses. We do NOT fork a second shell
//     path for this; see `executeCommand(_:timeout:lineCallback:)` below.
//
//  Design notes worth keeping:
//   - The tool is registered unconditionally (like todo_write). It is
//     read-only, so it is safe in every run that has tools at all, including
//     sub agents — a delegated "fix this and show me the diff" task needs it.
//   - Output is capped at 6000 characters: `git log` on a real repo is
//     unbounded, and one unbounded tool result is enough to blow out the
//     context window of a phone-sized budget.
//   - Refusals explain WHY and point at the escape hatch (`shell_execute`,
//     which streams on screen so the user sees and confirms it). A bare
//     "not allowed" only teaches the model to retry the same call.

import Foundation

private let gitLogger = AppLogger(category: "AIChatVM")

// MARK: - Tool

enum GitTool {
    static let name = "git"

    /// The ONLY actions this tool will run. All five are git verbs that cannot
    /// modify the working tree, the index, the ref namespace or the remote —
    /// they read objects and print text. Keep this list closed: an action
    /// missing from here is refused, so adding `commit` here means deciding
    /// on its safety explicitly, not inheriting it by accident.
    static let readOnlyActions = ["status", "diff", "log", "show", "branch"]

    /// Hard cap on the tool result we hand back to the model.
    static let maxResultChars = 6000

    /// Git commands here are cheap reads, but `log`/`diff` over a large repo
    /// is not instant. Generous relative to what these verbs need, small
    /// enough that a wedged run cannot hold the turn open for the 15 minutes
    /// `shell_execute` would allow.
    static let commandTimeout: TimeInterval = 120

    /// Characters we let through into the `path` and `args` strings.
    ///
    /// Both values end up inside a single `/bin/sh -c` command string, so a
    /// shell metacharacter here is command execution, not an argument. This
    /// is deliberately a WHITELIST rather than a blocklist of known-bad
    /// tokens: git accepts a very large flag surface, and "deny the ones I
    /// thought of" fails open the day git adds a new one.
    ///
    /// Deliberately NOT allowed: quotes, backslash, `$`, backtick, `;`, `|`,
    /// `&`, `<`, `>`, `(`, `)`, `{`, `}`, `!`, `#`, `*` (glob), and every
    /// control character. `#` is excluded even though it is a legal git
    /// revision (`HEAD~3^{/fix}`) because it also starts a shell comment.
    static func sanitizeToken(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allowed = CharacterSet.alphanumerics
            .union(.whitespaces)
            .union(CharacterSet(charactersIn: "-_./,:+=@%~[]"))
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return trimmed
    }

    /// Arguments refused for EVERY action.
    ///
    /// `--git-dir`/`--work-tree`/`--namespace` would point git at a
    /// repository the caller did not name; `--output=<file>` turns a read
    /// into a write; `--exec`/`--upload-pack` run arbitrary hooks or spawn
    /// remote helpers.
    static let alwaysDeniedArgs: [String] = [
        "--git-dir", "--work-tree", "--namespace", "--output",
        "--exec", "--upload-pack", "--reset", "--clean"
    ]

    /// Arguments refused for `branch` ONLY.
    ///
    /// `branch` is the trap: `git branch -D name` deletes a ref and
    /// `git branch -f main HEAD~1` rewrites one, both from the same verb we
    /// advertise for listing. These are harmless in `diff`/`log`/`show` /
    /// `status` (e.g. `-u` means "unified diff", not "set upstream"), so they
    /// are scoped to the one action where they mutate.
    static let branchDeniedArgs: [String] = [
        "-d", "-D", "--delete", "-m", "--move", "--copy", "-f", "--force",
        "--set-upstream-to", "-u", "--unset-upstream", "--edit-description",
        "--annotate"
    ]

    /// Returns the first offending token, or nil when `args` is safe for this
    /// action. Matching is per whitespace-separated token (including
    /// `--flag=value` forms) rather than by substring, so `log --no-merges`
    /// passes while `--delete` does not.
    static func dangerousArgument(in args: String, action: String) -> String? {
        let denied = GitTool.alwaysDeniedArgs
            + (action == "branch" ? GitTool.branchDeniedArgs : [])
        for token in args.components(separatedBy: .whitespacesAndNewlines)
            .filter({ !$0.isEmpty }) {
            for bad in denied {
                if token == bad || token.hasPrefix(bad + "=") { return token }
            }
        }
        return nil
    }
}

extension AIChatViewModel {

    static var gitToolDefinition: AgentToolDefinition {
        AgentToolDefinition(
            name: GitTool.name,
            description: """
                Read-only git access to a repository, executed inside the Linux sandbox \
                (iSH/Alpine, where git lives — the iOS app itself has no git binary).

                Prefer this over shell_execute for inspection: it is validated, capped in \
                length, and can never change repository state. Use it to see what changed \
                before you propose an edit, to read recent history, or to show a single \
                revision.

                REPOSITORY MUTATION IS NOT AVAILABLE HERE. `commit`, `push`, `reset --hard`, \
                `clean -fd`, `checkout -- <file>` and friends are refused with an explanation. \
                Use shell_execute for those: it streams the command on screen so the user \
                sees it and can confirm or stop it before anything is written.
                """,
            parameters: [
                "tool_title": AgentToolParam(
                    type: .string,
                    description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Check git status of OpenMinis repo', 'Show recent commit history'). Use the same language as the user."),
                "action": AgentToolParam(
                    type: .string,
                    description: "read-only git verb to run: status (working tree), diff (unstaged or --cached changes), log (history; add args like '--oneline -20'), show (one revision or file at a revision), branch (list local branches).",
                    enumValues: GitTool.readOnlyActions),
                "path": AgentToolParam(
                    type: .string,
                    description: "Repository directory: an absolute path in the sandbox (e.g. /var/minis/workspace/OpenMinis) or a path relative to /var/minis/workspace. Optional — defaults to /var/minis/workspace."),
                "args": AgentToolParam(
                    type: .string,
                    description: "Extra flags appended to the verb, e.g. '--oneline -20', '--cached', '--stat', or a revision like 'HEAD~3'. Only letters, digits and -_./,:+=@%~[] are accepted; anything else (quotes, $, ;, |, &) is rejected because it would be a shell injection."),
            ],
            required: ["tool_title", "action"],
            propertyOrdering: ["tool_title", "action", "path", "args"]
        )
    }

    // MARK: - Execution

    /// Runs inside executeSingleToolUse. Parse → validate the verb and both
    /// strings → run `git -c safe.directory=* -C <path> <action> [args]` in the
    /// iSH sandbox through the shared shell executor → return the text, capped.
    ///
    /// Async because the sandbox call is async; the @MainActor isolation of
    /// the view model is preserved (no Task hopping), matching the other
    /// shell-backed tools.
    func executeGit(from json: String) async -> FileToolResult {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return FileToolResult(
                output: "Error: the git tool received malformed arguments (expected a JSON object with an 'action' field).",
                success: false)
        }

        // ── action ────────────────────────────────────────────────────────
        let rawAction = (dict["action"] as? String) ?? ""
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !action.isEmpty else {
            return FileToolResult(
                output: "Error: missing 'action'. Expected one of: \(GitTool.readOnlyActions.joined(separator: ", ")).",
                success: false)
        }
        guard GitTool.readOnlyActions.contains(action) else {
            // The interesting case: the model asks for a state-changing verb.
            // Say what is refused, why, and the one place it may go instead —
            // otherwise the next turn is the same call again.
            gitLogger.warning("[git] refused action=\(action)")
            return FileToolResult(
                output: """
                    Refused: `git \(action)` is not available in this tool.

                    This tool exposes ONLY the read-only verbs (\(GitTool.readOnlyActions.joined(separator: ", "))). \
                    `\(action)` can modify repository state (the working tree, the index, refs, or the remote), \
                    and the repository here belongs to the user — it may hold uncommitted work — so a mutation \
                    is never run unattended by this tool.

                    To run it, use shell_execute instead: `git \(action) ...`. That path streams the command \
                    on screen, so the user sees it and can confirm or stop it before anything is written. \
                    Explain what you are about to do and why in that command's tool_title.
                    """,
                success: false)
        }

        // ── path ─────────────────────────────────────────────────────────
        // Optional, and resolved against the workspace root when relative:
        // the sandbox's cwd is not guaranteed to be (or be near) a repo, and
        // `git -C` needs an explicit directory. The default is the session's
        // shared workspace rather than "/" so a stray call cannot scan the
        // whole guest filesystem.
        let rawPath = (dict["path"] as? String) ?? ""
        let resolvedPath: String
        if rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedPath = Self.minisWorkspaceLinuxDir
        } else if let candidate = GitTool.sanitizeToken(rawPath) {
            if candidate.hasPrefix("/") {
                resolvedPath = candidate
            } else {
                resolvedPath = "\(Self.minisWorkspaceLinuxDir)/\(candidate)"
            }
        } else {
            return FileToolResult(
                output: """
                    Error: 'path' contains characters this tool cannot pass to a shell safely \
                    (only letters, digits and -_./,:+=@%~[] plus spaces are accepted). \
                    Rename the directory, or run the command with shell_execute and quote the path yourself.
                    """,
                success: false)
        }

        // ── args ─────────────────────────────────────────────────────────
        let rawArgs = (dict["args"] as? String) ?? ""
        var argsPart = ""
        if !rawArgs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let safeArgs = GitTool.sanitizeToken(rawArgs) else {
                return FileToolResult(
                    output: """
                        Error: 'args' contains characters this tool cannot pass to a shell safely \
                        (only letters, digits and -_./,:+=@%~[] plus spaces are accepted). \
                        Drop the quoting/expansion and pass plain flags, or use shell_execute.
                        """,
                    success: false)
            }
            if let offending = GitTool.dangerousArgument(in: safeArgs, action: action) {
                gitLogger.warning("[git] refused arg=\(offending) action=\(action)")
                return FileToolResult(
                    output: """
                        Refused: `git \(action) \(safeArgs)` includes `\(offending)`, which either changes repository \
                        state (deleting or rewriting a ref, discarding work, pushing) or redirects git's output into a \
                        file. This tool never runs a command that could write anything, so it is refused.

                        Keep \(action) read-only: for `branch`, list with no flags; for `log`, use `--oneline`, `-20`, \
                        `--stat`, `--author=`, `--since=`; for `diff`/`status`, use `--cached`, `--stat`, `-- <file>`. \
                        If you really need `\(offending)`, use shell_execute — it streams on screen so the user \
                        can confirm what is about to change.
                        """,
                    success: false)
            }
            argsPart = " " + safeArgs
        }

        // ── run in the sandbox ───────────────────────────────────────────
        // `-c safe.directory=*` is a per-invocation override, not a config
        // write: git refuses to operate on a repository it considers to have
        // "dubious ownership", and in the iSH sandbox the same on-disk repo is
        // routinely seen under a different uid than the one running git. That
        // single flag is the difference between a working tool and a confusing
        // "fatal: detected dubious ownership" on every call.
        //
        // Both values are single-quoted; they were whitelisted above, so
        // neither can contain a quote or a metacharacter.
        let command = "git -c safe.directory=* -C '\(resolvedPath)' \(action)\(argsPart)"

        // The shell tools need a session to mount the workspace buckets
        // against. Sub agents inherit the parent's id (fsSessionId), so this
        // only ever fails when the view model was never attached to a session.
        guard fsSessionId != nil else {
            return FileToolResult(
                output: "Error: no active shell session, so the Linux sandbox (where git runs) is unavailable. This is an app state problem, not a repository problem.",
                success: false)
        }

        let result: CommandResult
        do {
            // The per-line callback is only for streaming UI; git output is
            // returned in full below, so it is discarded here.
            result = try await executeCommand(command, timeout: GitTool.commandTimeout) { _ in }
        } catch {
            // Kernel not booted (iSH not started yet), cancellation, etc.
            return FileToolResult(
                output: "Error: the Linux sandbox could not run `\(command)`: \(error.localizedDescription). If the sandbox has never been opened this turn, opening the terminal once usually boots it.",
                success: false)
        }

        gitLogger.info("[git] action=\(action) path=\(resolvedPath) exit=\(result.exitCode) chars=\(result.output.count)")

        // ── assemble the answer ──────────────────────────────────────────
        // `executeCommand` already folded git's stderr into `output` (the
        // shell layer concatenates them) and appended "(exit code: N)" on
        // failure, so there is one stream here. Git's own diagnostics are
        // self-identifying (`fatal:`, `error:`, `warning:`, `hint:`), and the
        // explicit exit code is repeated below, so reading it is unambiguous.
        var text = "git \(action) in \(resolvedPath)\n\(result.output.trimmingCharacters(in: .whitespacesAndNewlines))"
        if result.exitCode != 0 {
            text += "\n[git exited with status \(result.exitCode) — the text above is the failure reason, most likely on stderr.]"
        }

        // Named failures the model would otherwise misread as "no repository".
        // Appended BEFORE truncation so the cap counts them too.
        if result.exitCode == 127 || result.output.contains(": git: not found")
            || result.output.contains("git: command not found") {
            text += "\n[Hint] git is not installed in the Linux sandbox. Run `apk add git` once (shell_execute) — it persists across sessions."
        } else if result.output.contains("not a git repository") {
            text += "\n[Hint] `\(resolvedPath)` is not inside a git repository. Pass the repo root (the directory containing .git) as `path`, e.g. /var/minis/workspace/<repo>."
        } else if result.output.contains("dubious ownership") {
            text += "\n[Hint] git refused the repository over ownership. This tool already passes `-c safe.directory=*`; if this still appears the sandbox copy of the repo is damaged."
        } else if result.exitCode == -1 && result.output.contains("timed out") {
            text += "\n[Hint] the command hit the \(Int(GitTool.commandTimeout))s limit. Narrow it (e.g. `--since=1.week.ago -50`) or run it with shell_execute and a larger timeout."
        }

        text = Self.truncateGitOutput(text)

        return FileToolResult(output: text, success: result.exitCode == 0)
    }

    /// Cap a git result to `GitTool.maxResultChars`, keeping the head AND the
    /// tail. Head-first only would hide the error line that ends a failed
    /// `git log`; tail-first would hide the command that produced it.
    static func truncateGitOutput(_ text: String) -> String {
        guard text.count > GitTool.maxResultChars else { return text }
        let total = text.count
        let half = GitTool.maxResultChars / 2
        return String(text.prefix(half))
            + "\n\n...\n\n"
            + String(text.suffix(half))
            + "\n\n[OUTPUT TRUNCATED] Showing the first & last \(half) of \(total) characters. Re-run with a narrower `args` (e.g. `-20`, `--stat`, a specific revision) to see the middle."
    }
}