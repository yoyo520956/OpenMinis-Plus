//
//  ToolClassification.swift
//  Minis
//
//  Which tools mutate state, and therefore which permission tiers must stop
//  them.
//
//  The mapping is per tool NAME because that is the one thing the dispatcher
//  already switches on. A tool that only ever reads (`file_read`,
//  `memory_get`, `read_image`) gets an empty set and runs in every tier —
//  including Plan Mode, where the whole point is that the agent can still look
//  around before it proposes something.
//
//  Two entry points are honest about their uncertainty rather than guessing:
//    * `shell_execute` is always classified as mutating. Parsing the command
//      to decide whether `ls` is safe would be a sandbox escape by another
//      name (a command can be a read in one moment and a wipe in the next), so
//      it never lands in the read-only set.
//    * MCP tools (`mcp_*`) are always mutating: what they do is defined on the
//      other side of the connection and cannot be known here.
//

import Foundation

enum ToolClassification {
    /// Side effects of one tool call, by tool name.
    ///
    /// Unknown tools are treated as fully mutating: a tool added in a later
    /// build, or one whose name this build does not recognise, must not silently
    /// run unattended under a tier that was only ever validated against the
    /// tools known at the time.
    static func sideEffects(of toolName: String) -> ToolSideEffect {
        switch toolName {
        case "file_read", "read_image", "memory_get", "memory_list":
            return []
        case "memory_write":
            return [.writesFiles]
        case "file_write":
            return [.writesFiles]
        case "file_edit":
            return [.writesFiles]
        case "shell_execute", "shell_session":
            return [.runsShell, .writesFiles]
        case "browser_use":
            return [.usesNetwork, .writesFiles]
        case "git_status", "git_diff", "git_log", "git_show", "git_blame":
            return []
        case "git_commit", "git_branch", "git_checkout", "git_stage", "git_reset":
            return [.mutatesRepo]
        case "subagent_task", "subagent_status", "subagent_steer", "subagent_cancel":
            return [.spawnsAgent]
        default:
            if toolName.hasPrefix("mcp_") { return [.callsMCP, .usesNetwork] }
            return ToolSideEffect.allMutating
        }
    }

    /// Whether a tier lets this tool run unattended.
    static func isBlocked(toolName: String, mode: AgentPermissionMode) -> Bool {
        let effects = sideEffects(of: toolName)
        guard !effects.isEmpty else { return false }   // read-only: always fine
        switch mode {
        case .plan:
            // Nothing that changes state may run at all.
            return true
        case .act:
            // It runs, but only after the user allows it — the decision is made
            // by the approval flow, not here.
            return false
        case .yolo:
            return false
        }
    }

    /// The sentence returned to the model when Plan Mode blocks a call. Written
    /// for a reader (the model) that can act on it: it says which tier is active
    /// and what to do instead, so the agent turns around and produces a plan
    /// rather than retrying the same tool.
    static func planModeRefusal(toolName: String) -> String {
        """
        当前是计划模式（Plan Mode），不会执行任何改动操作，因此未执行「\(toolName)」。

        请改用只读方式了解现状，然后给出方案：要改哪些文件、每条改动的具体内容、以及执行顺序。
        如果方案已经完整，直接输出计划即可，不要再调用「\(toolName)」——它在这个模式下永远会被拒绝。
        用户切到执行模式或全权限后，才会真正执行。
        """
    }
}