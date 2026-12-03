//
//  SecondaryFolders.swift
//  Minis
//
//  Extra directories the user attaches from the Files app, so the agent can
//  read and write outside the default workspace sandbox.
//
//  Three folder concepts get mixed up constantly, so they are kept strictly
//  apart here (and spelled out in the UI, because the ambiguity is the whole
//  problem):
//
//    * Workspace / Project Root — the currently-open project directory. The
//      sandbox only allows writing inside it by default.
//    * Secondary Folders — OTHER directories the user explicitly attached.
//      Read/write, but their rules and skills are NOT loaded automatically.
//    * AGENTS.md — a project instruction file sitting inside a folder. Codex
//      reads it automatically when it enters a directory; it holds the
//      conventions, the do-not-touch list and the commands.
//
//  Attaching a folder is read/write only. It deliberately does not pull in
//  rules or skills, which is what keeps "I attached a repo" from silently
//  changing how the agent behaves.
//
//  iOS side: an attached directory is an out-of-sandbox URL, so it is kept as
//  a security-scoped bookmark. Bookmarks survive relaunch and app updates; a
//  stale one is dropped rather than retried forever.
//

import Foundation
import CoreServices

/// A directory the user attached.
struct SecondaryFolder: Identifiable, Equatable, Codable {
    /// Stable id (bookmark-derived once, then fixed) so a re-attach of the same
    /// directory does not create a second row.
    let id: String
    var name: String
    /// The path as the user sees it in Files, for display only.
    var displayPath: String
    /// Security-scoped bookmark data. Never shown, never logged.
    var bookmarkData: Data
    var attachedAt: Date

    static func == (lhs: SecondaryFolder, rhs: SecondaryFolder) -> Bool { lhs.id == rhs.id }
}

@MainActor
final class SecondaryFoldersStore: ObservableObject {
    static let shared = SecondaryFoldersStore()

    @Published private(set) var folders: [SecondaryFolder] = []

    private static let storageKey = "agent.secondaryFolders.v1"
    private static let logger = AppLogger(category: "SecondaryFolders")

    /// Bookmark options: prefer an app-scoped bookmark over the user-visible
    /// one. App-scoped bookmarks stop resolving after an app update or restore,
    /// which is the correct trade here — a stale reference to a directory the
    /// user has since removed is worse than a re-attach prompt.
    private static let bookmarkOptions: URL.BookmarkCreationOptions = [.withSecurityScope]

    private init() {
        load()
    }

    // MARK: Attach / detach

    /// Attach a directory picked by the user. `url` must already be
    /// security-scope accessed by the caller.
    ///
    /// Returns the attached folder, or nil if the URL could not be bookmarked
    /// (an iCloud placeholder that cannot be materialised, for instance).
    @discardableResult
    func attach(_ url: URL) -> SecondaryFolder? {
        do {
            let data = try url.bookmarkData(options: Self.bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
            let id = Self.stableID(for: url)
            let folder = SecondaryFolder(
                id: id,
                name: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent,
                displayPath: url.path,
                bookmarkData: data,
                attachedAt: Date()
            )
            if let idx = folders.firstIndex(where: { $0.id == id }) {
                folders[idx] = folder          // re-attach: refresh the bookmark
            } else {
                folders.append(folder)
            }
            save()
            return folder
        } catch {
            Self.logger.error("attach: bookmark failed for \(url.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    func detach(id: String) {
        folders.removeAll { $0.id == id }
        save()
    }

    // MARK: Resolve

    /// Resolve a stored folder to a usable URL, or nil when it is gone (the
    /// directory was moved or deleted). A stale entry is dropped on resolve so
    /// the list does not accumulate dead rows.
    func resolvedURL(for folder: SecondaryFolder) -> URL? {
        var stale = false
        var url: URL?
        do {
            var resolved = try URL(resolvingBookmarkData: folder.bookmarkData, options: Self.bookmarkOptions, relativeTo: nil, bookmarkDataIsStale: &stale)
            if stale {
                // Refresh in place: the directory still exists, only the
                // bookmark went stale (an app update, a device restore).
                let refreshed = try resolved.bookmarkData(options: Self.bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
                if let idx = folders.firstIndex(where: { $0.id == folder.id }) {
                    folders[idx].bookmarkData = refreshed
                    save()
                }
            }
            url = resolved
        } catch {
            Self.logger.error("resolve: \(folder.displayPath) is gone (\(error.localizedDescription))")
            detach(id: folder.id)
        }
        return url
    }

    /// All attached folders that still exist, each with its security scope
    /// started. The caller must `stopAccessing` every URL it gets back (or use
    /// `withScopedFolders`, which does it for you).
    func accessibleFolders() -> [(folder: SecondaryFolder, url: URL)] {
        folders.compactMap { folder in
            guard let url = resolvedURL(for: folder) else { return nil }
            guard url.startAccessingSecurityScopedResource() else { return nil }
            return (folder, url)
        }
    }

    /// Run `body` with every attached folder scope-started, releasing all of
    /// them afterwards.
    func withScopedFolders<R>(_ body: ([URL]) throws -> R) rethrows -> R {
        let scoped = accessibleFolders().map(\.url)
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        return try body(scoped)
    }

    // MARK: Persistence

    private func save() {
        do {
            let data = try JSONEncoder().encode(folders)
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        } catch {
            Self.logger.error("save: \(error.localizedDescription)")
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey) else { return }
        do {
            folders = try JSONDecoder().decode([SecondaryFolder].self, from: data)
        } catch {
            Self.logger.error("load: \(error.localizedDescription) — dropping stored folders")
            folders = []
        }
    }

    /// A directory's stable identity: its canonical path. Two attachments of
    /// the same directory must be one row, or the picker would let the user
    /// attach the same folder twice and see it listed twice.
    private static func stableID(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}