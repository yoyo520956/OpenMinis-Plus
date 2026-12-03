//
//  AgentPermissionMode.swift
//  Minis
//
//  The three permission tiers, modelled on how Cline / Codex CLI / Claude Code
//  / OpenCode / Aider all expose the same idea under different names:
//
//      plan  — only propose, never touch anything
//      act   — ask before every single action
//      yolo  — run everything without asking
//
//  The names come from that family of tools on purpose. Cline calls its
//  top tier "YOLO Mode (Enable all commands)", Codex CLI exposes it as
//  `--dangerously-bypass-approvals-and-sandbox`, Claude Code as
//  `--dangerously-skip-permissions`, OpenCode as `--auto`, Aider as
//  `--yes-always`. Same three tiers in every one of them; only the flag name
//  and the colour of the warning differ.
//
//  The red accent in the UI is a DANGER indicator only — it does not name the
//  mode and it does not mean anything is currently running.
//

import Foundation

/// Which tier of autonomy the agent runs at.
enum AgentPermissionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Plan Mode — the agent may read, search and reason, and must return a
    /// plan. Every mutating tool is refused with an explanation, so the model
    /// is told it is in Plan Mode rather than silently getting an error.
    case plan
    /// Act Mode — every mutating action is shown to the user and waits for an
    /// explicit Allow/Deny before it runs.
    case act
    /// YOLO Mode — nothing is checked and nothing is asked. File edits, shell
    /// commands, browser and MCP tools all run unattended.
    case yolo

    var id: String { rawValue }

    var title: String {
        switch self {
        case .plan: return "计划模式"
        case .act:  return "执行模式"
        case .yolo: return "全权限"
        }
    }

    var subtitle: String {
        switch self {
        case .plan: return "只出方案，不动手"
        case .act:  return "每个动作弹一次确认，你点允许才执行"
        case .yolo: return "文件改动、终端命令、浏览器、MCP 工具全部自动放行"
        }
    }

    /// SF Symbol name for the tier.
    var symbolName: String {
        switch self {
        case .plan: return "text.badge.checkmark"
        case .act:  return "hand.raised.fill"
        case .yolo: return "bolt.trianglebadge.exclamationmark.fill"
        }
    }

    /// The warning shown under the picker. YOLO states plainly what it removes.
    var warningText: String? {
        switch self {
        case .plan, .act: return nil
        case .yolo: return "关掉了所有安全检查，AI 执行什么都不再请示。只建议在可信的本地项目里用。"
        }
    }

    /// Comparable tiers are ordered least → most permissive.
    var rank: Int {
        switch self {
        case .plan: return 0
        case .act:  return 1
        case .yolo: return 2
        }
    }
}

/// What a tool call actually does, which is what decides whether a tier has to
/// stop it. This is about side effects, not about the tool's name: `file_read`
/// is observably read-only, `shell_execute` can wipe a directory, so the two
/// sit on opposite sides of the line even though both run through the same
/// dispatcher.
struct ToolSideEffect: OptionSet {
    var rawValue: Int

    /// Creates something, or changes something that already exists.
    static let writesFiles    = ToolSideEffect(rawValue: 1 << 0)
    /// Runs a command in the shell.
    static let runsShell      = ToolSideEffect(rawValue: 1 << 1)
    /// Touches git history (commit/branch/checkout), not just reads it.
    static let mutatesRepo    = ToolSideEffect(rawValue: 1 << 2)
    /// Talks to the network from the device.
    static let usesNetwork    = ToolSideEffect(rawValue: 1 << 3)
    /// Calls out to an MCP server, whose behaviour is not known here.
    static let callsMCP       = ToolSideEffect(rawValue: 1 << 4)
    /// Delegates to a sub agent, which can itself do all of the above.
    static let spawnsAgent    = ToolSideEffect(rawValue: 1 << 5)

    /// Anything that changes state on the device, in a repo, or elsewhere.
    /// Read-only tools carry none of these bits.
    static let allMutating: ToolSideEffect = [
        .writesFiles, .runsShell, .mutatesRepo, .usesNetwork, .callsMCP, .spawnsAgent
    ]

    /// Short label for the confirmation card, listing what this call can do.
    var summary: String {
        var parts: [String] = []
        if contains(.writesFiles) { parts.append("写文件") }
        if contains(.runsShell)   { parts.append("执行命令") }
        if contains(.mutatesRepo) { parts.append("改动仓库") }
        if contains(.usesNetwork) { parts.append("访问网络") }
        if contains(.callsMCP)    { parts.append("调用 MCP") }
        if contains(.spawnsAgent) { parts.append("启动子代理") }
        return parts.isEmpty ? "执行操作" : parts.joined(separator: " · ")
    }
}