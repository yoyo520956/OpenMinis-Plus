//
//  ToolApprovalSheet.swift
//  Minis
//
//  The prompt Act Mode raises before every mutating action.
//
//  Design constraints, from the three tiers' behaviour:
//    * it must state WHAT will run and what it can touch, because a bare
//      "allow?" makes the user rubber-stamp;
//    * it must be answerable in one tap while the agent loop is suspended —
//      the model is waiting, so the sheet is modal and its buttons are the only
//      way out besides denying;
//    * "allow for this turn" is offered separately, because a task that needs
//      twelve edits is otherwise twelve interruptions.
//
//  The red accent is the danger colour used across the app for destructive
//  actions; it is not a mode name and carries no other meaning.
//

import SwiftUI

/// Modal approval card for one waiting tool call.
struct ToolApprovalSheet: View {
    let request: PendingToolApproval
    let onDecision: (ToolApprovalDecision) -> Void

    @State private var showDetail = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                header
                previewCard
                effectsRow
                Spacer(minLength: 0)
                actions
            }
            .padding(20)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("允许这次操作？")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled()
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(.blue, in: Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text("AI 想要执行")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(request.toolName)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Preview

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("具体内容")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(request.preview.isEmpty ? "（未提供）" : request.preview)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: Effects

    private var effectsRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "scope")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(request.effects.summary)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    // MARK: Actions

    private var actions: some View {
        VStack(spacing: 10) {
            Button {
                onDecision(ToolApprovalDecision(approved: true, rememberForTurn: false))
            } label: {
                Text("允许")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)

            Button {
                onDecision(ToolApprovalDecision(approved: true, rememberForTurn: true))
            } label: {
                Text("这一轮都允许")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            Button {
                onDecision(ToolApprovalDecision(approved: false, rememberForTurn: false))
            } label: {
                Text("拒绝")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(.red)
        }
    }
}

/// Hosts the approval sheet above the chat and forwards decisions to the store.
///
/// Kept as its own modifier so the presentation rule (exactly one sheet, driven
/// by store state rather than by whichever tool call happened to arrive first)
/// lives in one place.
struct ToolApprovalPresenter: ViewModifier {
    @StateObject private var store = PermissionModeStore.shared

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(
                get: { store.pending.map { ApprovalItem(id: $0.id) } },
                set: { _ in }
            )) { item in
                if let request = store.pending, request.id == item.id {
                    ToolApprovalSheet(request: request) { decision in
                        store.resolve(decision, for: request.id)
                    }
                    .presentationDetents([.medium])
                }
            }
    }
}

extension View {
    /// Present Act Mode's approval sheet whenever a tool call is waiting.
    func toolApprovalPresenter() -> some View {
        modifier(ToolApprovalPresenter())
    }
}

/// Sheets need an Identifiable item; `PendingToolApproval` is Equatable but not
/// Identifiable, and wrapping it keeps the binding type simple.
private struct ApprovalItem: Identifiable {
    let id: String
}