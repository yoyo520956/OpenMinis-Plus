//
//  SnapshotManager+Content.swift
//  Minis
//
//  [feat-opencode-import] Reads a file's pre-change content back out of the
//  snapshot pool. SnapshotManager (①) stores and restores blobs but never needed
//  to hand one back as data — the change-review sheet (②) does, because a diff
//  has to show both sides.
//
//  Lives in its own file as an extension rather than inside SnapshotManager:
//  reading content back is a consumer's need, and folding it into the manager
//  would grow the type that owns the retention policy with API that has nothing
//  to do with retention.
//

import Foundation

extension AIChatViewModel {

    /// Reading a snapshot's stored bytes.
    enum SnapshotContent {

        /// The bytes a specific snapshot captured for `path`, or nil when that
        /// snapshot does not cover the file (never modified, or over the size
        /// cap so nothing was stored).
        static func bytes(sessionId: String, snapshotId: String, path: String) -> Data? {
            guard let manifest = SnapshotManager.readManifest(sessionId: sessionId, snapshotId: snapshotId),
                  let entry = manifest.files.first(where: { $0.path == path }),
                  entry.existed,
                  let sha = entry.blob else { return nil }
            return blobData(sessionId: sessionId, sha256: sha)
        }

        /// The most recent snapshot for this session that captured `path`, read
        /// back as bytes.
        ///
        /// Walks newest-first and takes the first hit: if the agent edited the
        /// same file twice, the newest capture is the content the *current* state
        /// replaced, which is exactly what a review sheet needs to show.
        static func latest(sessionId: String, path: String) -> Data? {
            for manifest in SnapshotManager.manifests(sessionId: sessionId) {
                guard let entry = manifest.files.first(where: { $0.path == path }),
                      entry.existed,
                      let sha = entry.blob else { continue }
                if let data = blobData(sessionId: sessionId, sha256: sha) {
                    return data
                }
            }
            return nil
        }

        /// One content-addressed blob. Missing blob = nil rather than an error:
        /// retention may have swept it, and that is a normal state, not a bug.
        private static func blobData(sessionId: String, sha256: String) -> Data? {
            let url = SnapshotLayout.blobURL(
                sessionDir: SnapshotLayout.sessionDir(sessionId),
                sha256: sha256
            )
            return try? Data(contentsOf: url)
        }
    }
}