//
//  PermissionModeStore.swift
//  Minis
//
//  Where the active tier lives, and the async hand-off that Act Mode needs.
//
//  Act Mode is the interesting case: the tool call has already been made by the
//  model, so the agent loop is suspended mid-turn and needs to wait for a human
//  decision. That makes the gate async, not a boolean check. The store holds a
//  pending request and resumes the suspended call with Allow or Deny.
//
//  Tiers are stored globally (UserDefaults) rather than per session, because
//  the tier is a property of how much the user trusts the app on this device
//  right now — flipping it in one chat and having the next chat still run
//  unattended would be a nasty surprise. A per-session override is still
//  supported for callers that need one; it lapses when the session ends.
//

import Foundation

/// One tool call waiting for the user's decision.
struct PendingToolApproval: Identifiable, Equatable {
    let id: String
    let toolName: String
    /// One-line description of what the call will do, built from its arguments.
    let preview: String
    let effects: ToolSideEffect
    let requestedAt: Date

    static func == (lhs: PendingToolApproval, rhs: PendingToolApproval) -> Bool { lhs.id == rhs.id }
}

/// A user's answer to one pending approval.
struct ToolApprovalDecision: Equatable {
    let approved: Bool
    /// When true, the user asked not to be asked again for the rest of this
    /// turn — the same call keeps running without further prompts.
    let rememberForTurn: Bool
}

@MainActor
final class PermissionModeStore: ObservableObject {
    static let shared = PermissionModeStore()

    /// The active tier. Backed by UserDefaults so it survives relaunch; the
    /// default is `act`, the tier that asks, because a build that shipped
    /// defaulting to `yolo` would be choosing for the user in the one direction
    /// that cannot be undone after the fact.
    @Published private(set) var mode: AgentPermissionMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: Self.storageKey) }
    }

    /// The call currently waiting for an answer, if any. Driving this from
    /// `@Published` state (rather than presenting from the tool dispatcher)
    /// keeps exactly one approval sheet alive no matter how many tool calls
    /// are queued behind it.
    @Published private(set) var pending: PendingToolApproval?

    /// Continuations parked while the user decides. Keyed by approval id so a
    /// cancelled sheet cannot resume the wrong call.
    private var waiters: [String: CheckedContinuation<ToolApprovalDecision, Never>] = [:]

    /// Ids the user approved "for this turn", consumed by the gate so later
    /// calls of the same tool in the same turn skip the prompt.
    private var rememberedForTurn: Set<String> = []

    private static let storageKey = "agent.permissionMode.v1"

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.storageKey)
        self.mode = AgentPermissionMode(rawValue: raw ?? "") ?? .act
    }

    func setMode(_ newMode: AgentPermissionMode) {
        guard newMode != mode else { return }
        mode = newMode
        // Switching tiers while something waits would leave a parked
        // continuation with no answer, so resolve anything outstanding first.
        // A tier change is not an answer to "may I run this", so pending calls
        // are refused rather than silently allowed under the new tier.
        if let pending {
            resume(pending, with: ToolApprovalDecision(approved: false, rememberForTurn: false))
        }
        rememberedForTurn.removeAll()
    }

    /// True when `toolName` is approved to run right now without asking.
    ///
    /// The one entry point the tool dispatcher calls before running anything.
    func isAllowed(toolName: String) -> Bool {
        !ToolClassification.isBlocked(toolName: toolName, mode: mode)
    }

    /// Ask the user, and wait. Returns their decision.
    ///
    /// Suspends the calling task; the sheet resumes it via `resolve(_:)`. A
    /// cancellation (the user stops the whole run) resolves as a denial, so a
    /// parked tool can never hang the agent loop forever.
    func requestApproval(
        id: String,
        toolName: String,
        preview: String,
        effects: ToolSideEffect
    ) async -> ToolApprovalDecision {
        if rememberedForTurn.contains(id) {
            return ToolApprovalDecision(approved: true, rememberForTurn: true)
        }
        if isAllowed(toolName: toolName) {
            return ToolApprovalDecision(approved: true, rememberForTurn: false)
        }

        let request = PendingToolApproval(
            id: id,
            toolName: toolName,
            preview: preview,
            effects: effects,
            requestedAt: Date()
        )
        pending = request

        let decision = await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                waiters[id] = continuation
                // A cancellation that arrives before the user answers must not
                // leave the continuation parked with nothing to resume it.
                if Task.isCancelled { self.finish(id, decision: ToolApprovalDecision(approved: false, rememberForTurn: false)) }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in
                self?.finish(id, decision: ToolApprovalDecision(approved: false, rememberForTurn: false))
            }
        })

        if decision.rememberForTurn { rememberedForTurn.insert(id) }
        if pending?.id == id { pending = nil }
        return decision
    }

    /// The user answered. Safe to call for an id that is no longer waiting.
    func resolve(_ decision: ToolApprovalDecision, for id: String) {
        finish(id, decision: decision)
    }

    /// Clear the per-turn exemptions, e.g. when a new turn starts.
    func resetTurnExemptions() {
        rememberedForTurn.removeAll()
    }

    private func resume(_ request: PendingToolApproval, with decision: ToolApprovalDecision) {
        guard let continuation = waiters.removeValue(forKey: request.id) else { return }
        continuation.resume(returning: decision)
    }

    private func finish(_ id: String, decision: ToolApprovalDecision) {
        if let pending, pending.id == id { self.pending = nil }
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume(returning: decision)
        }
    }
}