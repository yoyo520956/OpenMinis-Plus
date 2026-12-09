//
//  WQGrantManager.swift
//  MinisApp
//
//  Scoped authorization ("grants") for the `apple-wqfiles` native offload.
//
//  WQ Files' worse_query core can reach other apps' data containers. This
//  manager is the authorization layer that decides, at the native dispatch
//  point (WQFilesOffload.m -> WQFilesOffloadBridge -> here), whether the
//  agent may perform one concrete operation on one concrete path.
//
//  Model (see INTEGRATION-WQFILES.md / analysis §3):
//    Grant = who (session, or all sessions) × scope (container type /
//            bundle id / app group id / path prefix) × access level × expiry
//  Levels are user-facing: none / read-only / write-only (blind) /
//  read-write / full. Write-only is *blind write*: create-only, never
//  overwrite, never read back. Delete / purge / restore are dangerous:
//  even a `full` grant only yields `.needsConfirmation` for them, never a
//  silent allow.
//
//  Storage: persistent grants in UserDefaults as Codable JSON; session
//  grants in memory only and dropped by `resetSessionGrants(for:)`
//  (mirroring OffloadPermissionManager's session-grant lifecycle).
//  Audit: metadata only (time, session, operation, scope value, path,
//  decision) — never file contents — kept as a bounded in-memory ring
//  plus NSLog, so a settings/log surface can be attached later.
//

import Foundation

// MARK: - Access level

public enum WQAccessLevel: Int, Codable, CaseIterable {
    case none = 0
    case readOnly = 1
    case writeOnly = 2   // blind write: create-only
    case readWrite = 3
    case full = 4        // includes dangerous ops, still per-action confirmed

    public var displayName: String {
        switch self {
        case .none: return "No Access"
        case .readOnly: return "Read Only"
        case .writeOnly: return "Write Only (Blind)"
        case .readWrite: return "Read & Write"
        case .full: return "Full (with confirmation for dangerous actions)"
        }
    }
}

// MARK: - Operations

public enum WQOperation: String, Codable, CaseIterable {
    // Read group
    case list
    case read
    case measure
    // Create group (blind-write capable)
    case create
    case blindWrite
    // Modify-existing group
    case overwrite
    case copyIn
    case moveIn
    case rename
    // Dangerous group
    case delete
    case purge
    case backup
    case restore

    /// Operations that must be confirmed by the user for every single
    /// action, even when a `full` grant covers them.
    public var requiresPerActionConfirmation: Bool {
        switch self {
        case .delete, .purge, .restore:
            return true
        default:
            return false
        }
    }

    public var isDangerous: Bool {
        switch self {
        case .delete, .purge, .backup, .restore:
            return true
        default:
            return false
        }
    }
}

// MARK: - Level -> operations (pure)

public enum WQAccessPolicy {

    /// The pure level → allowed-operations mapping. Kept free of any
    /// state so it can be unit-tested in isolation.
    public static func operations(allowedBy level: WQAccessLevel) -> Set<WQOperation> {
        switch level {
        case .none:
            return []
        case .readOnly:
            return [.list, .read, .measure]
        case .writeOnly:
            // Blind write ONLY: create a new file. No list/read (cannot
            // see what is there), no overwrite (cannot destroy what it
            // cannot see), no delete.
            return [.create, .blindWrite]
        case .readWrite:
            return [.list, .read, .measure,
                    .create, .blindWrite,
                    .overwrite, .copyIn, .moveIn, .rename]
        case .full:
            return Set(WQOperation.allCases)
        }
    }

    public static func level(_ level: WQAccessLevel, allows operation: WQOperation) -> Bool {
        operations(allowedBy: level).contains(operation)
    }
}

// MARK: - Grant

public struct WQGrant: Codable, Identifiable, Equatable {

    public enum ScopeKind: String, Codable, CaseIterable {
        case containerType  // scopeValue: "appData" | "appGroup" | "extensionData" | "appBundle" | "systemData" | "systemGroup"
        case bundle         // scopeValue: a bundle id, e.g. "com.tencent.xin"
        case appGroup       // scopeValue: a group id, e.g. "group.net.whatsapp.WhatsApp.shared"
        case pathPrefix     // scopeValue: an absolute path prefix

        /// Higher = more specific = wins during matching.
        var specificity: Int {
            switch self {
            case .containerType: return 1
            case .bundle, .appGroup: return 2
            case .pathPrefix: return 3
            }
        }
    }

    public let id: UUID
    public var scopeKind: ScopeKind
    public var scopeValue: String
    public var level: WQAccessLevel
    /// nil = persistent grant applying to all sessions.
    public var sessionId: String?
    /// nil = no expiry (only meaningful for persistent grants).
    public var expiresAt: Date?
    public var grantedAt: Date

    public init(id: UUID = UUID(),
                scopeKind: ScopeKind,
                scopeValue: String,
                level: WQAccessLevel,
                sessionId: String? = nil,
                expiresAt: Date? = nil,
                grantedAt: Date = Date()) {
        self.id = id
        self.scopeKind = scopeKind
        self.scopeValue = scopeValue
        self.level = level
        self.sessionId = sessionId
        self.expiresAt = expiresAt
        self.grantedAt = grantedAt
    }

    public func isExpired(now: Date = Date()) -> Bool {
        if let expiresAt, expiresAt <= now { return true }
        return false
    }

    /// Whether this grant's scope covers the given target. `bundleId`
    /// carries the container's identifier as resolved by the native side
    /// (`wq_container_label`): a bundle id for app containers, a group id
    /// for app-group containers.
    func matches(bundleId: String?, path: String) -> Bool {
        switch scopeKind {
        case .bundle, .appGroup:
            return bundleId != nil && bundleId == scopeValue
        case .pathPrefix:
            return path == scopeValue || path.hasPrefix(scopeValue.hasSuffix("/") ? scopeValue : scopeValue + "/")
        case .containerType:
            // Container type is derived from the path layout by the
            // caller; a containerType grant matches when the caller
            // passes the type as the bundleId slot's companion — see
            // WQGrantManager.check(containerType:...) overload. The
            // path-based fallback here matches nothing, so a type grant
            // can never accidentally widen to all paths.
            return false
        }
    }

    /// Length of the matched scope, used as a tie-breaker so a longer
    /// (more specific) path prefix beats a shorter one.
    var scopeSpecificityScore: Int {
        scopeKind.specificity * 100_000 + scopeValue.count
    }
}

// MARK: - Decision

public enum WQAuthorizationDecision: Equatable {
    /// Covered by a grant; proceed.
    case allowed(grantId: UUID)
    /// No covering grant, or the covering level does not include the op.
    case denied(reason: String)
    /// Covered by a `full` grant, but the operation is dangerous and
    /// must be confirmed by the user for this action.
    case needsConfirmation(grantId: UUID, operation: WQOperation)
}

// MARK: - Audit

public struct WQAuditEntry: Codable, Equatable {
    public var timestamp: Date
    public var sessionId: String?
    public var operation: WQOperation
    public var bundleId: String?
    public var path: String
    public var decision: String   // "allowed" | "denied" | "needsConfirmation"
    public var grantId: UUID?
    // Metadata only. File contents are NEVER recorded here.
}

// MARK: - Manager

public final class WQGrantManager {

    public static let shared = WQGrantManager()

    private let defaults: UserDefaults
    private let storageKey = "wqfiles.grants.v1"
    private let lock = NSLock()

    /// Persistent grants (all sessions), persisted to UserDefaults.
    public private(set) var persistentGrants: [WQGrant] = []
    /// Session grants, memory only.
    private var sessionGrants: [WQGrant] = []

    /// Bounded audit ring (metadata only).
    public private(set) var auditLog: [WQAuditEntry] = []
    private let auditLimit = 500

    private let logger = AppLogger(category: "WQGrant")

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    // MARK: Storage

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([WQGrant].self, from: data) else {
            persistentGrants = []
            return
        }
        persistentGrants = decoded
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(persistentGrants) {
            defaults.set(data, forKey: storageKey)
        }
    }

    // MARK: Grant management

    @discardableResult
    public func addGrant(_ grant: WQGrant) -> WQGrant {
        lock.lock(); defer { lock.unlock() }
        if grant.sessionId == nil {
            persistentGrants.append(grant)
            persist()
        } else {
            sessionGrants.append(grant)
        }
        return grant
    }

    public func revokeGrant(id: UUID) {
        lock.lock(); defer { lock.unlock() }
        persistentGrants.removeAll { $0.id == id }
        sessionGrants.removeAll { $0.id == id }
        persist()
    }

    public func revokeAllGrants() {
        lock.lock(); defer { lock.unlock() }
        persistentGrants.removeAll()
        sessionGrants.removeAll()
        persist()
    }

    /// Drop all grants bound to one session (call on session end/delete,
    /// alongside OffloadPermissionManager.resetSessionGrants).
    public func resetSessionGrants(for sessionId: String) {
        lock.lock(); defer { lock.unlock() }
        sessionGrants.removeAll { $0.sessionId == sessionId }
    }

    // MARK: Matching

    /// The most specific, non-expired grant covering the target, among
    /// persistent grants and grants for `sessionId`. Most-specific-first:
    /// pathPrefix > bundle/appGroup > containerType; longer scope value
    /// wins ties.
    public func bestGrant(bundleId: String?, containerType: String?, path: String, sessionId: String?) -> WQGrant? {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        let candidates = (persistentGrants + sessionGrants).filter { grant in
            guard !grant.isExpired(now: now) else { return false }
            if let grantSession = grant.sessionId, grantSession != sessionId { return false }
            switch grant.scopeKind {
            case .containerType:
                return containerType != nil && grant.scopeValue == containerType
            case .bundle, .appGroup, .pathPrefix:
                return grant.matches(bundleId: bundleId, path: path)
            }
        }
        return candidates.max { $0.scopeSpecificityScore < $1.scopeSpecificityScore }
    }

    // MARK: Check (the dispatch-point entry)

    /// Decide whether `operation` on `path` (in the container identified
    /// by `bundleId` / `containerType`) may proceed for `sessionId`.
    /// Every call is audit-logged, whatever the outcome.
    public func check(operation: WQOperation,
                      bundleId: String?,
                      containerType: String? = nil,
                      path: String,
                      sessionId: String?) -> WQAuthorizationDecision {
        let decision: WQAuthorizationDecision
        if let grant = bestGrant(bundleId: bundleId, containerType: containerType, path: path, sessionId: sessionId) {
            if WQAccessPolicy.level(grant.level, allows: operation) {
                if operation.requiresPerActionConfirmation {
                    decision = .needsConfirmation(grantId: grant.id, operation: operation)
                } else {
                    decision = .allowed(grantId: grant.id)
                }
            } else {
                decision = .denied(reason: "Grant \(grant.id) level \(grant.level.displayName) does not include operation \(operation.rawValue)")
            }
        } else {
            decision = .denied(reason: "No WQ grant covers this target; access is denied by default")
        }
        recordAudit(operation: operation, bundleId: bundleId, path: path, sessionId: sessionId, decision: decision)
        return decision
    }

    /// Boolean convenience for callers that cannot surface a
    /// confirmation UI: dangerous operations return `false` here
    /// (they come back as `.needsConfirmation`, never a silent allow).
    public func isAllowed(operation: WQOperation,
                          bundleId: String?,
                          containerType: String? = nil,
                          path: String,
                          sessionId: String?) -> Bool {
        if case .allowed = check(operation: operation, bundleId: bundleId, containerType: containerType, path: path, sessionId: sessionId) {
            return true
        }
        return false
    }

    // MARK: Audit

    private func recordAudit(operation: WQOperation, bundleId: String?, path: String, sessionId: String?, decision: WQAuthorizationDecision) {
        let label: String
        let grantId: UUID?
        switch decision {
        case .allowed(let id): label = "allowed"; grantId = id
        case .needsConfirmation(let id, _): label = "needsConfirmation"; grantId = id
        case .denied: label = "denied"; grantId = nil
        }
        let entry = WQAuditEntry(timestamp: Date(), sessionId: sessionId, operation: operation,
                                 bundleId: bundleId, path: path, decision: label, grantId: grantId)
        lock.lock()
        auditLog.append(entry)
        if auditLog.count > auditLimit { auditLog.removeFirst(auditLog.count - auditLimit) }
        lock.unlock()
        logger.info("wq-bridge: \(label) op=\(operation.rawValue) bundle=\(bundleId ?? "-") path=\(path)")
    }
}
