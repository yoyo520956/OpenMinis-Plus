//
//  WQFilesOffload.h
//  MinisApp
//
//  Native offload handler for `apple-wqfiles` — scoped access to other
//  apps' data containers through the vendored WQ Files core
//  (src/ios/WQFilesCore, GPL-3.0-or-later).
//

#ifndef WQFilesOffload_h
#define WQFilesOffload_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Authorization decision returned by the handler below. Mirrors
/// WQFilesAuthDecision in WQFilesOffloadBridge.swift.
typedef NS_ENUM(NSInteger, WQFilesAuthorizationDecision) {
    WQFilesAuthorizationDenied = 0,
    WQFilesAuthorizationAllowed = 1,
    /// Covered by a grant, but the operation is dangerous and needs a
    /// per-action user confirmation; the handler refuses in that case.
    WQFilesAuthorizationNeedsConfirmation = 2,
};

/// Injectable authorization callback, queried at the dispatch point
/// BEFORE any wq_* function runs. `operation` is a WQOperation raw value
/// ("list", "read", "measure", "create", "blindWrite", "overwrite",
/// "delete", ...). `bundleId` is the target container's identifier as
/// resolved by wq_container_label (bundle id or app-group id; may be nil
/// when the container has no readable identity — mutations are denied
/// in that case). `sessionId` comes from the caller's --session flag
/// and may be nil.
typedef WQFilesAuthorizationDecision (^WQFilesAuthorizationHandler)(
    NSString *operation,
    NSString *_Nullable bundleId,
    NSString *path,
    NSString *_Nullable sessionId);

/// Install a custom authorization handler (e.g. from tests). Passing nil
/// restores the default behaviour.
void wqfiles_offload_set_authorization_handler(WQFilesAuthorizationHandler _Nullable handler);

/// Install the production handler, which forwards to the Swift
/// WQFilesOffloadBridge / WQGrantManager. Called by
/// +[WQFilesOffloadBridge installAuthorizationHandler].
void wqfiles_offload_install_swift_bridge(void);

/// Register the apple-wqfiles native handler.
void wqfiles_offload_register(void);

NS_ASSUME_NONNULL_END

#endif /* WQFilesOffload_h */
