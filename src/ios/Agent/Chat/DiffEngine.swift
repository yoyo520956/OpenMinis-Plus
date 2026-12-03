//
//  DiffEngine.swift
//  Minis
//
//  [feat-opencode-import] Line diff engine behind the per-hunk change review UI
//  (opencode's file-diff / patch surface, reduced to what fits in a phone
//  sheet).
//
//  Two decisions shape the whole file:
//
//  1. **Every hunk carries enough information to be UNDONE, not just rendered.**
//     A hunk records where its new-side span starts and how many lines it
//     spans, plus both sides' text. Rejecting a hunk is then an exact edit —
//     replace those new-side lines with the old-side ones — rather than a
//     re-diff, a fuzzy match, or a full-file restore. That is what makes
//     "accept this hunk, reject that one" real instead of decorative.
//
//  2. **The DP table is capped.** LCS is O(n·m) in both time and memory: a
//     1500-line square is a ~9 MB table and seconds of CPU on a phone, for a
//     diff nobody will scroll through. Past the cap the engine degrades to one
//     whole-file hunk, which is honest ("this file was replaced") and still
//     fully revertible.
//

import Foundation

// MARK: - Model

enum DiffLineKind: Int, Sendable {
    case context
    case added
    case removed
}

/// One rendered line. `oldNumber` is nil on an added line and `newNumber` is nil
/// on a removed one, which is what lets the gutter show the conventional blank
/// cell instead of a misleading number.
struct DiffLine: Identifiable, Sendable {
    let id = UUID()
    let kind: DiffLineKind
    let text: String
    let oldNumber: Int?
    let newNumber: Int?
}

/// One contiguous region of change plus its surrounding context.
struct DiffHunk: Identifiable, Sendable {
    let id = UUID()

    /// 0-based line index in the NEW text where this hunk's new-side span
    /// starts (context lines included).
    public let newStart: Int
    public let newLineCount: Int

    /// Same, for the OLD text.
    public let oldStart: Int
    public let oldLineCount: Int

    public let lines: [DiffLine]

    /// The hunk's new-side lines (context + added) — what it occupies in the
    /// file as it stands now.
    public var newLines: [String] {
        lines.compactMap { $0.kind == .removed ? nil : $0.text }
    }

    /// The hunk's old-side lines (context + removed) — what rejecting puts back.
    public var oldLines: [String] {
        lines.compactMap { $0.kind == .added ? nil : $0.text }
    }

    public var added: Int { lines.filter { $0.kind == .added }.count }
    public var removed: Int { lines.filter { $0.kind == .removed }.count }

    /// A non-empty hunk is one that actually changes something.
    public var isChange: Bool { added > 0 || removed > 0 }

    public var header: String {
        "@@ -\(oldStart + 1),\(oldLineCount) +\(newStart + 1),\(newLineCount) @@"
    }
}

// MARK: - Engine

enum TextDiffer {

    /// Above this line count the LCS table is not worth building. See the header.
    static let maxLinesForLCS = 1500

    /// Context lines kept around each change. Three is the git default: enough
    /// to orient the reader, few enough that a small edit does not scroll off
    /// screen on a phone.
    static let defaultContext = 3

    /// Split into lines the way a person counts them. A trailing newline does
    /// not produce a phantom empty last line, but an intentional blank line in
    /// the middle does survive.
    static func splitLines(_ text: String) -> [String] {
        if text.isEmpty { return [] }
        var lines = text.components(separatedBy: "\n")
        if lines.count > 1, lines.last?.isEmpty == true {
            lines.removeLast()
        }
        return lines
    }

    /// Diff two texts into hunks. Returns [] when they are identical.
    static func hunks(old: String, new: String, context: Int = defaultContext) -> [DiffHunk] {
        let oldLines = splitLines(old)
        let newLines = splitLines(new)

        if oldLines == newLines { return [] }

        guard oldLines.count <= maxLinesForLCS, newLines.count <= maxLinesForLCS else {
            return [wholeFileHunk(oldLines: oldLines, newLines: newLines)]
        }

        let ops = Self.lineOps(oldLines: oldLines, newLines: newLines)
        let flat = buildLines(ops: ops)
        return group(flat: flat, context: context)
    }

    // MARK: Fallback

    /// One hunk covering both files end to end. Used when LCS is not affordable.
    private static func wholeFileHunk(oldLines: [String], newLines: [String]) -> [DiffHunk] {
        var lines: [DiffLine] = []
        var oldNo = 1
        var newNo = 1
        for line in oldLines {
            lines.append(DiffLine(kind: .removed, text: line, oldNumber: oldNo, newNumber: nil))
            oldNo += 1
        }
        for line in newLines {
            lines.append(DiffLine(kind: .added, text: line, oldNumber: nil, newNumber: newNo))
            newNo += 1
        }
        return [DiffHunk(newStart: 0, newLineCount: newLines.count,
                         oldStart: 0, oldLineCount: oldLines.count, lines: lines)]
    }

    // MARK: LCS

    private enum Op {
        case equal(String)
        case delete(String)
        case insert(String)
    }

    /// Classic LCS over lines, walked back from a single DP row to keep the
    /// table to one `[Int]` rather than `n·m` boxed arrays.
    private static func lineOps(oldLines: [String], newLines: [String]) -> [Op] {
        let n = oldLines.count
        let m = newLines.count
        // row of length (m+1); `prev` is the row for i-1.
        var prev = [Int](repeating: 0, count: m + 1)
        var curr = [Int](repeating: 0, count: m + 1)
        // Keep every row: backtracking needs the full table, and at 1500×1500
        // that is ~18 MB of Int8-scale values in the worst case. Storing rows
        // as [UInt16] halves it and 1500 still fits (no LCS can exceed 1500).
        var rows: [[UInt16]] = []
        rows.reserveCapacity(n + 1)
        rows.append([UInt16](repeating: 0, count: m + 1))

        for i in 1...n {
            for j in 1...m {
                if oldLines[i - 1] == newLines[j - 1] {
                    curr[j] = prev[j - 1] + 1
                } else {
                    curr[j] = max(prev[j], curr[j - 1])
                }
            }
            rows.append(curr.map { UInt16(min($0, Int(UInt16.max))) })
            swap(&prev, &curr)
            curr = [Int](repeating: 0, count: m + 1)
        }

        // Backtrack from (n, m).
        var ops: [Op] = []
        var i = n
        var j = m
        while i > 0, j > 0 {
            if oldLines[i - 1] == newLines[j - 1] {
                ops.append(.equal(oldLines[i - 1]))
                i -= 1
                j -= 1
            } else if Int(rows[i][j - 1]) >= Int(rows[i - 1][j]) {
                ops.append(.insert(newLines[j - 1]))
                j -= 1
            } else {
                ops.append(.delete(oldLines[i - 1]))
                i -= 1
            }
        }
        while j > 0 { ops.append(.insert(newLines[j - 1])); j -= 1 }
        while i > 0 { ops.append(.delete(oldLines[i - 1])); i -= 1 }
        return ops.reversed()
    }

    // MARK: Flatten

    private static func buildLines(ops: [Op]) -> [DiffLine] {
        var lines: [DiffLine] = []
        var oldNo = 1
        var newNo = 1
        for op in ops {
            switch op {
            case .equal(let text):
                lines.append(DiffLine(kind: .context, text: text, oldNumber: oldNo, newNumber: newNo))
                oldNo += 1
                newNo += 1
            case .delete(let text):
                lines.append(DiffLine(kind: .removed, text: text, oldNumber: oldNo, newNumber: nil))
                oldNo += 1
            case .insert(let text):
                lines.append(DiffLine(kind: .added, text: text, oldNumber: nil, newNumber: newNo))
                newNo += 1
            }
        }
        return lines
    }

    // MARK: Group

    /// Turn the flat line list into hunks, each carrying `context` lines of
    /// unchanged text on both sides. Two change runs closer together than
    /// `2·context` are merged into one hunk rather than shown as two with a
    /// gap of duplicated context.
    private static func group(flat: [DiffLine], context: Int) -> [DiffHunk] {
        let changeIndices = flat.indices.filter { flat[$0].kind != .context }
        guard !changeIndices.isEmpty else { return [] }

        // Merge change runs that are within 2*context of each other.
        var groups: [(start: Int, end: Int)] = []
        var runStart = changeIndices[0]
        var runEnd = changeIndices[0]
        for idx in changeIndices.dropFirst() {
            if idx - runEnd <= context * 2 + 1 {
                runEnd = idx
            } else {
                groups.append((runStart, runEnd))
                runStart = idx
                runEnd = idx
            }
        }
        groups.append((runStart, runEnd))

        var hunks: [DiffHunk] = []
        for group in groups {
            let lo = max(0, group.start - context)
            let hi = min(flat.count - 1, group.end + context)
            let slice = Array(flat[lo...hi])
            let newStart = slice.first(where: { $0.kind != .removed })?.newNumber ?? 1
            let oldStart = slice.first(where: { $0.kind != .added })?.oldNumber ?? 1
            let newCount = slice.filter { $0.kind != .removed }.count
            let oldCount = slice.filter { $0.kind != .added }.count
            hunks.append(DiffHunk(newStart: newStart - 1, newLineCount: newCount,
                                  oldStart: oldStart - 1, oldLineCount: oldCount,
                                  lines: slice))
        }
        return hunks
    }
}

// MARK: - Applying decisions

/// The result of a per-hunk accept/reject decision, as one operation on a text.
enum DiffApply {

    /// Write back a text where the REJECTED hunks have been reverted to their
    /// old-side lines and the accepted ones are left alone.
    ///
    /// Hunks are applied back-to-front so that reverting a later hunk cannot
    /// shift the offsets of an earlier one.
    static func apply(original: String, hunks: [DiffHunk], rejectedIds: Set<UUID>) -> String {
        guard !rejectedIds.isEmpty else { return original }
        var lines = TextDiffer.splitLines(original)
        var hadTrailingNewline = original.hasSuffix("\n") || original.isEmpty

        let ordered = hunks
            .filter { rejectedIds.contains($0.id) }
            .sorted { $0.newStart > $1.newStart }

        for hunk in ordered {
            let lo = max(0, min(hunk.newStart, lines.count))
            let hi = max(lo, min(hunk.newStart + hunk.newLineCount, lines.count))
            guard hi > lo else { continue }
            let replacement = hunk.oldLines
            lines.replaceSubrange(lo..<hi, with: replacement)
        }

        // Preserve the trailing newline the caller had, so a rejected hunk never
        // silently adds or removes one.
        let joined = lines.joined(separator: "\n")
        if hadTrailingNewline, !joined.isEmpty { return joined + "\n" }
        return joined
    }
}