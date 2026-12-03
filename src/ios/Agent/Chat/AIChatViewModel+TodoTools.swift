//
//  AIChatViewModel+TodoTools.swift
//  Minis
//
//  [feat-opencode-import] Ported from opencode's `todowrite` tool
//  (packages/core/src/tool/plugin/todo.ts): the model keeps an explicit,
//  visible task list while it works, instead of a plan that only ever exists
//  inside its own context window.
//
//  On a phone this matters more than on a desktop: a long multi-step run is
//  otherwise an opaque spinner, and compaction silently drops the plan.
//

import Foundation

private let todoLogger = AppLogger(category: "AIChatVM")

// MARK: - Model

/// One todo item. `status` is a closed set so providers can render it as an
/// enum and the model cannot invent new states.
struct TodoItem: Codable, Identifiable, Equatable {
    let id: String
    var content: String
    var status: String

    static let pending = "pending"
    static let inProgress = "in_progress"
    static let completed = "completed"

    var isDone: Bool { status == TodoItem.completed }
}

// MARK: - Store

/// Session-scoped todo list. Observable so a chat card can bind to it without
/// touching the tool plumbing.
@MainActor
final class TodoStore: ObservableObject {
    static let shared = TodoStore()

    @Published private(set) var items: [TodoItem] = []

    private init() { load() }

    /// Replace the whole list. `todowrite` sends the complete list on every
    /// call — that is the contract opencode uses too. It keeps the model's
    /// view and ours identical, and makes a partial update impossible to
    /// express (which is what makes the list trustworthy).
    func replace(with newItems: [TodoItem]) {
        items = newItems
        persist()
    }

    func clear() {
        items = []
        persist()
    }

    /// Progress line + markdown checklist, for the tool result block.
    var rendered: String {
        guard !items.isEmpty else { return "Todo list is empty." }
        let done = items.filter { $0.isDone }.count
        var lines: [String] = ["Todo list updated — \(done)/\(items.count) done:", ""]
        for item in items {
            let mark: String
            switch item.status {
            case TodoItem.completed: mark = "[x]"
            case TodoItem.inProgress: mark = "[~]"
            default: mark = "[ ]"
            }
            lines.append("\(mark) \(item.content)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Persistence
    //
    // App Group JSON, the same container the memory tools use. Deliberately NOT
    // registered in the iSH fakefs meta.db: this list is app state, not files
    // the agent should go poking at with shell commands.

    nonisolated static var persistentURL: URL {
        AIChatViewModel.minisMemoryPersistentDir.appendingPathComponent("todos.json")
    }

    private func load() {
        let url = Self.persistentURL
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([TodoItem].self, from: data) else { return }
        items = decoded
    }

    private func persist() {
        let url = Self.persistentURL
        do {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(items)
            try data.write(to: url, options: .atomic)
            // Keep the iCloud v2 sync path informed, exactly as memory_write does.
            Task { @MainActor in
                await ChatStore.shared.markDirty(recordType: "SessionTodosV2", recordId: "current")
            }
        } catch {
            todoLogger.warning("[todo] persist failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Tool

enum TodoWriteTool {
    static let name = "todo_write"

    /// Task-status values, surfaced as an enum so the model cannot invent new
    /// ones (a `"dun"` status renders as pending and silently loses the update).
    static let statuses = [TodoItem.pending, TodoItem.inProgress, TodoItem.completed]
}

extension AIChatViewModel {

    static var todoWriteToolDefinition: AgentToolDefinition {
        let item = AgentSchemaNode.object(description: nil, properties: [
            (name: "content", node: .string(description: "Imperative, one line, specific: what will be true when it is done.")),
            (name: "status", node: .string(description: "pending = not started, in_progress = underway right now, completed = done.", enumValues: TodoWriteTool.statuses)),
            (name: "id", node: .string(description: "Stable id you invent for this item (e.g. \"t1\"). Reuse it across calls so edits stay attached to the same line.")),
        ], required: ["content", "status"])
        return AgentToolDefinition(
            name: TodoWriteTool.name,
            description: """
                Replace this session's todo list with the complete list you provide. \
                Send the FULL list every call — this is a replace, not a merge, so an item you \
                omit is dropped.

                Use it for work with 3 or more steps that the user will want to follow: a \
                checklist appears in the chat as you go. Use ONE item in_progress at a time, and \
                mark it completed before starting the next. Do not use it for single actions, \
                simple Q&A, or anything finished in one tool call.
                """,
            parameters: [
                "todos": AgentToolParam(
                    type: .array,
                    description: "The complete todo list, replacing whatever was there before.",
                    schema: .array(description: nil, items: item, minItems: 1, maxItems: 50))
            ],
            required: ["todos"],
            propertyOrdering: ["todos"]
        )
    }

    // MARK: - Execution

    /// Runs inside executeSingleToolUse. Parse → validate → replace the store →
    /// return the accepted checklist so the model and the user see one state.
    func executeTodoWrite(from json: String) -> FileToolResult {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = dict["todos"] as? [[String: Any]] else {
            return FileToolResult(
                output: "Error: Missing or malformed 'todos' (expected an array of objects with 'content' and 'status').",
                success: false)
        }

        var newItems: [TodoItem] = []
        var usedIds = Set<String>()
        for (index, entry) in raw.enumerated() {
            guard let content = (entry["content"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !content.isEmpty else {
                return FileToolResult(
                    output: "Error: todo #\(index + 1) has no 'content'.",
                    success: false)
            }
            let status = (entry["status"] as? String) ?? TodoItem.pending
            guard TodoWriteTool.statuses.contains(status) else {
                return FileToolResult(
                    output: "Error: todo #\(index + 1) has status \"\(status)\"; expected one of \(TodoWriteTool.statuses.joined(separator: ", ")).",
                    success: false)
            }
            // A duplicate id would make two rows look like one; make ids unique
            // rather than reject the whole call.
            var id = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if id.isEmpty { id = "t\(index + 1)" }
            var suffix = 2
            while usedIds.contains(id) {
                id = "\(id)-\(suffix)"
                suffix += 1
            }
            usedIds.insert(id)
            newItems.append(TodoItem(id: id, content: content, status: status))
        }

        // At most one item may be in_progress — otherwise the checklist shows
        // three things "underway" and the model stops finishing anything.
        let activeCount = newItems.filter { $0.status == TodoItem.inProgress }.count
        if activeCount > 1 {
            return FileToolResult(
                output: "Error: \(activeCount) items are in_progress. Keep exactly one in_progress at a time, and mark it completed before starting the next.",
                success: false)
        }

        TodoStore.shared.replace(with: newItems)
        todoLogger.info("[todowrite] \(newItems.count) items, \(activeCount) in progress")
        return FileToolResult(output: TodoStore.shared.rendered, success: true)
    }
}