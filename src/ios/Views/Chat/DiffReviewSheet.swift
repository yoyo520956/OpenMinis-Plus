//
//  DiffReviewSheet.swift
//  Minis
//
//  [feat-opencode-import] The per-hunk accept/reject review sheet — the UI half
//  of the change-review ticket. The engine is DiffEngine; this file is only
//  presentation plus the decision state.
//
//  Why per-hunk and not a single "undo": an agent's edit usually contains one
//  good change and one bad one (the right fix in the wrong place, a helpful
//  rename plus an over-eager blank-line sweep). Whole-file undo throws away the
//  good half. Rejecting one hunk is exact — it swaps that hunk's new-side lines
//  back for its old-side ones — so nothing here has to guess what the user
//  meant.
//
//  Presentation notes (the ones that are easy to get wrong on a phone):
//   - Semantic colours and a text-only sign column, so it reads the same in
//     light and dark without a second theme table.
//   - A horizontal scroll for long code lines instead of wrapping, because a
//     wrapped diff line no longer lines up with its neighbour.
//   - Both gutters stay laid out even when one side has no number, so the
//     code column never shifts left and right as the eye moves down.
//

import SwiftUI

// MARK: - Sheet

struct DiffReviewSheet: View {
    let filePath: String
    let beforeText: String
    let afterText: String
    /// Whether rejecting is possible. False when there is no snapshot to restore
    /// from (the change was made by something that did not capture one), and the
    /// sheet then becomes a read-only viewer — still useful for the decision.
    let canRevert: Bool
    /// Writes the reverted text and returns a one-line, user-facing result.
    /// @MainActor because it reaches the view model's path resolver and the
    /// snapshot manager, both main-actor isolated.
    let onSaveRejects: @MainActor (String) async -> String

    @Environment(\.dismiss) private var dismiss

    @State private var rejected: Set<UUID> = []
    @State private var busy = false
    @State private var resultMessage: String?
    @State private var showResult = false

    private let hunks: [DiffHunk]

    init(filePath: String,
         beforeText: String,
         afterText: String,
         canRevert: Bool,
         onSaveRejects: @escaping (String) async -> String) {
        self.filePath = filePath
        self.beforeText = beforeText
        self.afterText = afterText
        self.canRevert = canRevert
        self.onSaveRejects = onSaveRejects
        self.hunks = TextDiffer.hunks(old: beforeText, new: afterText)
    }

    private var totalAdded: Int { hunks.reduce(0) { $0 + $1.added } }
    private var totalRemoved: Int { hunks.reduce(0) { $0 + $1.removed } }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if hunks.isEmpty {
                    emptyState
                } else {
                    summary
                    diffList
                    footer
                }
            }
            .background(Color(.systemBackground))
            .navigationTitle(fileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .alert(resultMessage ?? "", isPresented: $showResult) {
                Button("OK", role: .cancel) { }
            }
        }
    }

    // MARK: Chrome

    private var fileName: String {
        (filePath as NSString).lastPathComponent
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Done") { dismiss() }
                .disabled(busy)
        }
        ToolbarItem(placement: .confirmationAction) {
            if canRevert, !rejected.isEmpty, !busy {
                Button("Save \(rejected.count) Revert\(rejected.count == 1 ? "" : "s")") {
                    Task { await save() }
                }
                .fontWeight(.semibold)
            }
        }
    }

    // MARK: Summary

    private var summary: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(filePath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(hunks.count) change\(hunks.count == 1 ? "" : "s") · \(totalAdded) added · \(totalRemoved) removed")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            countChip(count: totalAdded, sign: "+", color: .green)
            countChip(count: totalRemoved, sign: "−", color: .red)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground))
    }

    private func countChip(count: Int, sign: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Text(sign).fontWeight(.bold)
            Text("\(count)")
                .monospacedDigit()
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.14), in: Capsule())
    }

    // MARK: List

    private var diffList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(hunks) { hunk in
                    hunkCard(hunk)
                }
            }
            .padding(.vertical, 12)
        }
    }

    private func hunkCard(_ hunk: DiffHunk) -> some View {
        let isRejected = rejected.contains(hunk.id)
        return VStack(alignment: .leading, spacing: 0) {
            // Hunk header: the conventional @@ range plus the decision control.
            HStack(spacing: 8) {
                Text(hunk.header)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if canRevert {
                    decisionButton(hunk: hunk, isRejected: isRejected)
                } else {
                    Text("Keep")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(.secondarySystemBackground))

            // Lines.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(hunk.lines) { line in
                    DiffLineRow(line: line)
                }
            }
            .padding(.vertical, 4)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isRejected ? Color.red.opacity(0.45) : Color(.separator).opacity(0.5),
                              lineWidth: isRejected ? 1.5 : 0.5)
        )
        .opacity(isRejected ? 0.55 : 1)
        .padding(.horizontal, 12)
    }

    private func decisionButton(hunk: DiffHunk, isRejected: Bool) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                if isRejected {
                    rejected.remove(hunk.id)
                } else {
                    rejected.insert(hunk.id)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isRejected ? "arrow.uturn.backward" : "checkmark")
                    .font(.caption2.weight(.bold))
                Text(isRejected ? "Revert" : "Keep")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(isRejected ? .red : .green)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background((isRejected ? Color.red : Color.green).opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            if rejected.isEmpty {
                Text("Every hunk stays as the agent wrote it")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Button("Revert All") {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        rejected = Set(hunks.filter { $0.isChange }.map { $0.id })
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.red)
                Button("Keep All") {
                    withAnimation(.easeInOut(duration: 0.15)) { rejected.removeAll() }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground))
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "checkmark.circle")
                .font(.system(size: 42))
                .foregroundStyle(.green)
            Text("No changes")
                .font(.headline)
            Text("This file already reads the way the agent left it.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
    }

    // MARK: Action

    private func save() async {
        busy = true
        defer { busy = false }
        let reverted = DiffApply.apply(original: afterText, hunks: hunks, rejectedIds: rejected)
        resultMessage = await onSaveRejects(reverted)
        showResult = true
    }
}

// MARK: - Line row

/// One diff line: two line-number gutters, a sign, and the code.
///
/// The gutters are fixed-width and always present (a `-` line shows an empty
/// new-number cell), so the code column never shifts sideways while reading —
/// the single most common thing that makes an ad-hoc diff view unreadable.
private struct DiffLineRow: View {
    let line: DiffLine

    private var tint: Color {
        switch line.kind {
        case .added: return .green
        case .removed: return .red
        case .context: return .clear
        }
    }

    private var sign: String {
        switch line.kind {
        case .added: return "+"
        case .removed: return "−"
        case .context: return " "
        }
    }

    private var background: Color {
        switch line.kind {
        case .added: return Color.green.opacity(0.12)
        case .removed: return Color.red.opacity(0.12)
        case .context: return Color.clear
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(line.oldNumber.map(String.init) ?? "")
                .frame(width: 34, alignment: .trailing)
            Text(line.newNumber.map(String.init) ?? "")
                .frame(width: 34, alignment: .trailing)
            Text(sign)
                .frame(width: 14, alignment: .center)
                .foregroundStyle(line.kind == .context ? Color.clear : tint)
                .fontWeight(.semibold)
            Text(line.text.isEmpty ? " " : line.text)
                .lineLimit(1)
                .padding(.leading, 6)
                .padding(.trailing, 10)
        }
        .font(.system(size: 12, weight: .regular, design: .monospaced))
        .foregroundStyle(line.kind == .context ? Color.primary : tint)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 1)
        .background(background)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(accessibilityKind) \(line.text)")
    }

    private var accessibilityKind: String {
        switch line.kind {
        case .added: return "added line"
        case .removed: return "removed line"
        case .context: return "unchanged line"
        }
    }
}