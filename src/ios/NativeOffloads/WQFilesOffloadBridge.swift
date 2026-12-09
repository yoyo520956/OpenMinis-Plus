//
//  WQFilesOffloadBridge.swift
//  MinisApp
//
//  Swift bridge for the `apple-wqfiles` native offload.
//  WQFilesOffload.m (ObjC) calls into this class at its dispatch point —
//  before any wq_* mutating function runs — and this class forwards the
//  query to WQGrantManager, the scoped-grant authorization layer.
//  Following the SessionsOffloadBridge pattern: synchronous @objc entry
//  points returning simple values the ObjC handler can consume.
//

import Foundation

private let logger = AppLogger(category: "WQFilesOffload")

/// Authorization decision codes shared with WQFilesOffload.m.
@objc public enum WQFilesAuthDecision: Int {
    case denied = 0
    case allowed = 1
    /// Covered by a grant, but the operation is dangerous and needs a
    /// per-action user confirmation the shell dispatch cannot perform;
    /// the ObjC handler must refuse with an explanatory error.
    case needsConfirmation = 2
}

@objc public class WQFilesOffloadBridge: NSObject {

    /// Install the Swift authorization handler into the ObjC offload.
    /// Call once during app startup (e.g. alongside the other offload
    /// registrations in ISHKernel boot, from Swift-reachable init, or from
    /// MinisApp's startup path). Until installed, WQFilesOffload.m uses
    /// its built-in default handler, which DENIES every mutating
    /// operation (fail-closed) while allowing reads to be checked here
    /// once installed.
    @objc public static func installAuthorizationHandler() {
        // Implemented in WQFilesOffload.m: installs an ObjC block that
        // forwards every authorization query to checkAuthorization below.
        wqfiles_offload_install_swift_bridge()
        logger.info("WQFilesOffloadBridge: authorization handler installed")
    }

    /// The authorization query. `operation` is a WQOperation raw value
    /// ("list", "read", "measure", "create", "blindWrite", "overwrite",
    /// "copyIn", "moveIn", "rename", "delete", "purge", "backup",
    /// "restore"). Returns a WQFilesAuthDecision raw value.
    @objc public static func checkAuthorization(operation: String,
                                                bundleId: String?,
                                                path: String,
                                                sessionId: String?) -> Int {
        guard let op = WQOperation(rawValue: operation) else {
            logger.info("WQFilesOffloadBridge: unknown operation '\(operation)' — denied")
            return WQFilesAuthDecision.denied.rawValue
        }
        let decision = WQGrantManager.shared.check(operation: op,
                                                    bundleId: bundleId,
                                                    path: path,
                                                    sessionId: sessionId)
        switch decision {
        case .allowed:
            return WQFilesAuthDecision.allowed.rawValue
        case .needsConfirmation:
            return WQFilesAuthDecision.needsConfirmation.rawValue
        case .denied(let reason):
            logger.info("WQFilesOffloadBridge: denied op=\(operation) path=\(path): \(reason)")
            return WQFilesAuthDecision.denied.rawValue
        }
    }
}
