//
//  WQFilesOffload.m
//  MinisApp
//
//  Native offload handler for `apple-wqfiles`.
//  Subcommands: apps, list, read, size, create, write, delete
//
//  Every subcommand is authorized at THIS dispatch point (never in the
//  guest shell) through the injectable WQFilesAuthorizationHandler,
//  which in production forwards to the Swift WQGrantManager. The
//  default handler (nothing installed) is fail-closed for mutations:
//  reads are denied too until the Swift bridge is installed, because
//  other apps' data is private by default.
//
//  Vendored core: src/ios/WQFilesCore (WQ Files, GPL-3.0-or-later).
//

#import <Foundation/Foundation.h>
#import "WQFilesOffload.h"
#import "NativeOffloadUtils.h"
#include "kernel/native_offload.h"
#include <sys/stat.h>

// WQ Files core (vendored, see src/ios/WQFilesCore/VENDORED.md)
#import "WQAccess.h"
#import "WQLaunchServices.h"

// Swift bridge — generated header when available (same pattern as
// SessionsOffload.m); otherwise a local declaration of the same class.
#if __has_include("Minis-Swift.h")
#import "Minis-Swift.h"
#else
@interface WQFilesOffloadBridge : NSObject
+ (NSInteger)checkAuthorizationWithOperation:(NSString *)operation
                                    bundleId:(NSString *)bundleId
                                        path:(NSString *)path
                                   sessionId:(NSString *)sessionId;
@end
#endif

static NSString *const TOOL_NAME = @"apple-wqfiles";

static NSString *const HELP_TEXT =
    @"apple-wqfiles - Access other apps' data containers (WQ Files core)\n"
     "\n"
     "USAGE:\n"
     "  apple-wqfiles [command] [options]\n"
     "\n"
     "COMMANDS:\n"
     "  apps                List app/extension data containers (LaunchServices)\n"
     "  list <path>         List a folder inside an app's container\n"
     "  read <path>         Read a file (text, or base64 when binary)\n"
     "  size <path>         Total size of a folder tree\n"
     "  create <path>       Create a NEW file (blind write: never overwrites)\n"
     "  write <path>        Overwrite an existing file (version-checked)\n"
     "  delete <path>       Delete a file or empty folder (always confirmed)\n"
     "\n"
     "OPTIONS:\n"
     "  --text <text>       Content for create/write (else read from stdin)\n"
     "  --session <id>      Session id the grant lookup is scoped to\n"
     "  --max-bytes <n>     Cap for 'read' (default 1048576)\n"
     "  --help, -h          Show this help message\n"
     "  --compact           Minimize JSON output\n"
     "  -q, --quiet         Output only data field\n"
     "\n"
     "All access is grant-controlled (WQGrantManager): no grant, no access.\n"
     "Paths are absolute iOS container paths, e.g. the ones 'apps' returns.\n";

// MARK: - Authorization

static WQFilesAuthorizationHandler g_authorizationHandler = nil;

void wqfiles_offload_set_authorization_handler(WQFilesAuthorizationHandler handler) {
    g_authorizationHandler = [handler copy];
}

void wqfiles_offload_install_swift_bridge(void) {
    g_authorizationHandler = [^WQFilesAuthorizationDecision(NSString *operation,
                                                            NSString *bundleId,
                                                            NSString *path,
                                                            NSString *sessionId) {
        NSInteger d = [WQFilesOffloadBridge checkAuthorizationWithOperation:operation
                                                                   bundleId:bundleId
                                                                       path:path
                                                                  sessionId:sessionId];
        return (WQFilesAuthorizationDecision)d;
    } copy];
}

/// Resolve the container identity for a path: wq_container_label works on
/// container folders; for a file inside a container, walk up until a
/// label is found or the filesystem root is reached.
static NSString *wqfiles_label_for_path(NSString *path) {
    NSString *dir = path;
    for (int i = 0; i < 8 && dir.length > 1; i++) {
        NSString *label = wq_container_label(dir);
        if (label.length) return label;
        dir = [dir stringByDeletingLastPathComponent];
    }
    return nil;
}

/// The authorization gate. Returns YES only when the operation may
/// proceed right now. On NO, `decisionOut` explains why (denied vs.
/// needs-confirmation) so the caller can phrase the error.
static BOOL wqfiles_authorize(NSString *operation, NSString *path,
                              NSString *sessionId,
                              WQFilesAuthorizationDecision *decisionOut) {
    NSString *bundleId = wqfiles_label_for_path(path);
    WQFilesAuthorizationDecision decision;
    if (g_authorizationHandler) {
        decision = g_authorizationHandler(operation, bundleId, path, sessionId);
    } else {
        // Fail-closed default: nothing installed, nothing allowed.
        decision = WQFilesAuthorizationDenied;
    }
    if (decisionOut) *decisionOut = decision;
    return decision == WQFilesAuthorizationAllowed;
}

static int wqfiles_auth_error(int stdout_fd, NSString *action, NSString *path,
                              WQFilesAuthorizationDecision decision, BOOL compact, BOOL quiet) {
    NSString *message = (decision == WQFilesAuthorizationNeedsConfirmation)
        ? [NSString stringWithFormat:@"Operation on %@ is covered by a grant but is dangerous and requires per-action user confirmation, which the shell cannot perform. Confirm it in the Minis app instead.", path]
        : [NSString stringWithFormat:@"Permission denied: no WQ grant covers this operation on %@. Grant access in Settings > Permissions (WQ Files).", path];
    NSDictionary *err = noff_json_error(TOOL_NAME, action, NOFF_ERR_AUTHORIZATION_DENIED, message);
    noff_emit_json(stdout_fd, err, compact, quiet);
    return NOFF_EXIT_AUTH_DENIED;
}

/// Hard refusals that no grant can override (mirrors the analysis §3.4):
/// backup storage is never written/deleted through the generic path.
static BOOL wqfiles_is_hard_refused(NSString *path, BOOL mutation) {
    if (wq_is_backup_storage_path(path)) return YES;
    if (mutation && wq_is_protected_folder(path)) return YES;
    return NO;
}

// MARK: - Subcommands

static int cmd_apps(int stdout_fd, NSString *sessionId, BOOL compact, BOOL quiet) {
    // Listing the container catalogue itself is a `list` operation with
    // no single target container; it is authorized against the first
    // container path once known, and denied as a whole when no grant
    // exists at all for the session. We approximate the catalogue scope
    // with the container-type pseudo target used by WQGrantManager:
    // bundleId nil + path of the Data containers root.
    NSString *root = @"/private/var/mobile/Containers/Data/Application";
    WQFilesAuthorizationDecision decision;
    if (!wqfiles_authorize(@"list", root, sessionId, &decision)) {
        return wqfiles_auth_error(stdout_fd, @"apps", root, decision, compact, quiet);
    }
    NSArray<NSString *> *paths = wq_ls_container_paths(nil);
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *p in paths ?: @[]) {
        NSString *label = wq_container_label(p);
        NSMutableDictionary *item = [NSMutableDictionary dictionary];
        item[@"path"] = p;
        if (label) {
            item[@"bundle_id"] = label;
            NSString *name = wq_display_name(label);
            if (name) item[@"name"] = name;
        }
        [items addObject:item];
    }
    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"apps", @{@"containers": items, @"count": @(items.count)});
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

static int cmd_list(NSString *path, int stdout_fd, NSString *sessionId, BOOL compact, BOOL quiet) {
    WQFilesAuthorizationDecision decision;
    if (!wqfiles_authorize(@"list", path, sessionId, &decision)) {
        return wqfiles_auth_error(stdout_fd, @"list", path, decision, compact, quiet);
    }
    NSString *errorText = nil;
    NSArray<NSString *> *entries = wq_list(path, &errorText);
    if (!entries) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"list", NOFF_ERR_NO_DATA,
                                            errorText ?: @"Could not list folder");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_ERROR;
    }
    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"list",
                                              @{@"path": path, @"entries": entries, @"count": @(entries.count)});
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

static int cmd_read(NSString *path, NSUInteger maxBytes, int stdout_fd, NSString *sessionId, BOOL compact, BOOL quiet) {
    WQFilesAuthorizationDecision decision;
    if (!wqfiles_authorize(@"read", path, sessionId, &decision)) {
        return wqfiles_auth_error(stdout_fd, @"read", path, decision, compact, quiet);
    }
    NSString *errorText = nil;
    NSData *data = wq_read(path, maxBytes, &errorText);
    if (!data) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"read", NOFF_ERR_NO_DATA,
                                            errorText ?: @"Could not read file");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_ERROR;
    }
    NSMutableDictionary *payload = [NSMutableDictionary dictionary];
    payload[@"path"] = path;
    payload[@"size"] = @(data.length);
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (text) {
        payload[@"encoding"] = @"utf8";
        payload[@"content"] = text;
    } else {
        payload[@"encoding"] = @"base64";
        payload[@"content"] = [data base64EncodedStringWithOptions:0];
    }
    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"read", payload);
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

static int cmd_size(NSString *path, int stdout_fd, NSString *sessionId, BOOL compact, BOOL quiet) {
    WQFilesAuthorizationDecision decision;
    if (!wqfiles_authorize(@"measure", path, sessionId, &decision)) {
        return wqfiles_auth_error(stdout_fd, @"size", path, decision, compact, quiet);
    }
    unsigned long long bytes = 0;
    WQMeasureResult r = wq_measure_tree(path, nil, &bytes);
    if (r == WQMeasureResultMissing) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"size", NOFF_ERR_NO_DATA, @"Path does not exist");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_ERROR;
    }
    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"size",
                                              @{@"path": path, @"bytes": @(bytes),
                                                @"complete": @(r == WQMeasureResultKnown)});
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

static NSData *wqfiles_content(int argc, char **argv, int stdin_fd) {
    NSString *text = noff_find_arg(argc, argv, "--text");
    if (!text) text = noff_read_stdin(stdin_fd);
    return text ? [text dataUsingEncoding:NSUTF8StringEncoding] : nil;
}

static int cmd_create(int argc, char **argv, NSString *path, int stdin_fd, int stdout_fd,
                      NSString *sessionId, BOOL compact, BOOL quiet) {
    // Blind write: create-only. An existing target is refused here, in
    // the bridge, regardless of grants — overwriting requires `write`.
    struct stat st;
    if (wq_stat(path, &st)) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"create", NOFF_ERR_INVALID_ARGS,
                                            @"Target already exists; 'create' never overwrites. Use 'write' with a read-write grant.");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }
    if (wqfiles_is_hard_refused(path, YES)) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"create", NOFF_ERR_AUTHORIZATION_DENIED,
                                            @"This path is protected and cannot be written through apple-wqfiles.");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_AUTH_DENIED;
    }
    WQFilesAuthorizationDecision decision;
    if (!wqfiles_authorize(@"create", path, sessionId, &decision)) {
        return wqfiles_auth_error(stdout_fd, @"create", path, decision, compact, quiet);
    }
    NSData *data = wqfiles_content(argc, argv, stdin_fd);
    if (!data) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"create", NOFF_ERR_INVALID_ARGS,
                                            @"No content provided. Use --text <text> or pipe via stdin.");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }
    NSString *errorText = nil;
    if (!wq_create_file(path, data, &errorText)) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"create", NOFF_ERR_INTERNAL_ERROR,
                                            errorText ?: @"Create failed");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_ERROR;
    }
    // Blind write: report success and path only — never read back,
    // never return a content hash (that would be a covert read).
    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"create",
                                              @{@"path": path, @"bytes": @(data.length), @"created": @YES});
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

static int cmd_write(int argc, char **argv, NSString *path, int stdin_fd, int stdout_fd,
                     NSString *sessionId, BOOL compact, BOOL quiet) {
    if (wqfiles_is_hard_refused(path, YES)) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"write", NOFF_ERR_AUTHORIZATION_DENIED,
                                            @"This path is protected and cannot be written through apple-wqfiles.");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_AUTH_DENIED;
    }
    WQFilesAuthorizationDecision decision;
    if (!wqfiles_authorize(@"overwrite", path, sessionId, &decision)) {
        return wqfiles_auth_error(stdout_fd, @"write", path, decision, compact, quiet);
    }
    NSData *data = wqfiles_content(argc, argv, stdin_fd);
    if (!data) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"write", NOFF_ERR_INVALID_ARGS,
                                            @"No content provided. Use --text <text> or pipe via stdin.");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }
    // Optimistic concurrency: capture the version after authorization,
    // write only if unchanged since (wq_write backs up before writing).
    NSDictionary *version = wq_file_version(path);
    NSString *errorText = nil;
    BOOL ok = version ? wq_write_if_unchanged(path, data, version, &errorText)
                      : wq_write(path, data, &errorText);
    if (!ok) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"write", NOFF_ERR_INTERNAL_ERROR,
                                            errorText ?: @"Write failed (the file may have changed since it was checked)");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_ERROR;
    }
    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"write",
                                              @{@"path": path, @"bytes": @(data.length), @"written": @YES});
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

static int cmd_delete(NSString *path, int stdout_fd, NSString *sessionId, BOOL compact, BOOL quiet) {
    if (wqfiles_is_hard_refused(path, YES)) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"delete", NOFF_ERR_AUTHORIZATION_DENIED,
                                            @"This path is protected and cannot be deleted through apple-wqfiles.");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_AUTH_DENIED;
    }
    // `delete` requiresPerActionConfirmation in WQGrantManager: even a
    // `full` grant returns NeedsConfirmation, and this handler refuses —
    // deletion must be confirmed in the app UI, not from the shell.
    WQFilesAuthorizationDecision decision;
    if (!wqfiles_authorize(@"delete", path, sessionId, &decision)) {
        return wqfiles_auth_error(stdout_fd, @"delete", path, decision, compact, quiet);
    }
    NSString *errorText = nil;
    if (!wq_delete(path, &errorText)) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"delete", NOFF_ERR_INTERNAL_ERROR,
                                            errorText ?: @"Delete failed");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_ERROR;
    }
    NSDictionary *result = noff_json_envelope(TOOL_NAME, @"delete",
                                              @{@"path": path, @"deleted": @YES});
    noff_emit_json(stdout_fd, result, compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

// MARK: - Handler

static int wqfiles_handler(int argc, char **argv,
                           int stdin_fd, int stdout_fd, int stderr_fd) {
    if (noff_has_flag(argc, argv, "--help") || noff_has_flag(argc, argv, "-h")) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        return NOFF_EXIT_SUCCESS;
    }

    BOOL compact = noff_has_flag(argc, argv, "--compact");
    BOOL quiet = noff_has_flag(argc, argv, "-q") || noff_has_flag(argc, argv, "--quiet");
    NSString *sessionId = noff_find_arg(argc, argv, "--session");
    NSString *subcmd = noff_get_subcommand(argc, argv);

    if ([subcmd isEqualToString:@"apps"]) {
        return cmd_apps(stdout_fd, sessionId, compact, quiet);
    }

    // noff_positional_args already skips argv[0] and the subcommand,
    // so the first returned element is the <path> argument.
    NSArray<NSString *> *positional = noff_positional_args(argc, argv);
    NSString *path = positional.firstObject;
    if (!path && ![subcmd isEqualToString:@"apps"]) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        NSDictionary *err = noff_json_error(TOOL_NAME, subcmd ?: @"", NOFF_ERR_INVALID_ARGS,
                                            @"Missing <path>. Use --help for details.");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }
    // Paths reaching wq_* must be absolute iOS paths; reject traversal.
    if (path && (![path hasPrefix:@"/"] || [path containsString:@".."])) {
        NSDictionary *err = noff_json_error(TOOL_NAME, subcmd, NOFF_ERR_INVALID_ARGS,
                                            @"Path must be absolute and contain no '..'.");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }

    if ([subcmd isEqualToString:@"list"]) {
        return cmd_list(path, stdout_fd, sessionId, compact, quiet);
    } else if ([subcmd isEqualToString:@"read"]) {
        NSString *maxStr = noff_find_arg(argc, argv, "--max-bytes");
        NSUInteger maxBytes = maxStr ? (NSUInteger)maxStr.longLongValue : 1024 * 1024;
        return cmd_read(path, maxBytes, stdout_fd, sessionId, compact, quiet);
    } else if ([subcmd isEqualToString:@"size"]) {
        return cmd_size(path, stdout_fd, sessionId, compact, quiet);
    } else if ([subcmd isEqualToString:@"create"]) {
        return cmd_create(argc, argv, path, stdin_fd, stdout_fd, sessionId, compact, quiet);
    } else if ([subcmd isEqualToString:@"write"]) {
        return cmd_write(argc, argv, path, stdin_fd, stdout_fd, sessionId, compact, quiet);
    } else if ([subcmd isEqualToString:@"delete"]) {
        return cmd_delete(path, stdout_fd, sessionId, compact, quiet);
    }

    noff_emit_help(stderr_fd, HELP_TEXT);
    NSDictionary *err = noff_json_error(TOOL_NAME, subcmd,
                                        NOFF_ERR_INVALID_ARGS,
                                        [NSString stringWithFormat:@"Unknown command '%@'. Valid commands: apps, list, read, size, create, write, delete. Use --help for details.", subcmd]);
    noff_emit_json(stdout_fd, err, compact, quiet);
    return NOFF_EXIT_INVALID_ARGS;
}

void wqfiles_offload_register(void) {
    int err = native_offload_add_handler("apple-wqfiles", wqfiles_handler);
    if (err == 0) {
        noff_ensure_guest_stub("/usr/local/bin/apple-wqfiles");
        NSLog(@"NativeOffloads: apple-wqfiles handler registered");
    } else {
        NSLog(@"NativeOffloads: failed to register apple-wqfiles handler (err=%d)", err);
    }
}
