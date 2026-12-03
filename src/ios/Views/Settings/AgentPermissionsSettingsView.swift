//
//  AgentPermissionsSettingsView.swift
//  Minis
//
//  Settings > Agent Runtime > Permissions & Folders
//
//  Two things live here, because they are the two knobs that decide how much
//  rope the agent gets:
//
//    1. the permission tier — Plan / Act / YOLO, the same three tiers every
//       tool in this family exposes (Cline's "YOLO Mode", Codex CLI's
//       --dangerously-bypass-approvals-and-sandbox, Claude Code's
//       --dangerously-skip-permissions, OpenCode's --auto, Aider's --yes-always);
//    2. Secondary Folders — extra directories attached from Files, read/write
//       only, with their rules and skills deliberately NOT loaded.
//
//  The look follows the rest of Settings: grouped list, a 21pt circular tinted
//  glyph per section header, native Section insets.
//

import SwiftUI
import UniformTypeIdentifiers

// MARK: - Permissions & Folders

struct AgentPermissionsSettingsView: View {
    @StateObject private var store = PermissionModeStore.shared
    @StateObject private var folders = SecondaryFoldersStore.shared
    @State private var showFolderPicker = false
    @State private var attachError: String?

    var body: some View {
        List {
            permissionSection
            if store.mode == .yolo { yoloWarningSection }
            foldersSection
            folderConceptsSection
        }
        .navigationTitle("权限与文件夹")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [UTType.folder],
            allowsMultipleSelection: false
        ) { result in
            handleFolderPick(result)
        }
        .alert("无法附加文件夹", isPresented: Binding(
            get: { attachError != nil },
            set: { if !$0 { attachError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(attachError ?? "")
        }
    }

    // MARK: Permission tier

    private var permissionSection: some View {
        Section {
            // Three cards, one per tier, in ascending order of permissiveness.
            // Custom rather than a segmented control: each tier needs a sentence
            // of explanation and the top one needs a warning, and a segmented
            // control has nowhere to put either.
            ForEach(AgentPermissionMode.allCases) { mode in
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        store.setMode(mode)
                    }
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: mode.symbolName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(accent(for: mode), in: Circle())

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(mode.title)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if store.mode == mode {
                                    Text("使用中")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(accent(for: mode), in: Capsule())
                                }
                            }
                            Text(mode.subtitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        if store.mode == mode {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.bold))
                                .foregroundStyle(accent(for: mode))
                        }
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }
        } header: {
            // Matches the tinted-glyph header used by the other Settings pages.
            SettingsSectionHeader(title: "AI 权限档位", symbol: "lock.shield.fill", tint: .indigo)
        } footer: {
            Text("档位决定 AI 能不能替你改文件、跑命令。可以随时切换，切换后立即生效。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var yoloWarningSection: some View {
        Section {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text("全权限已开启")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                    Text(AgentPermissionMode.yolo.warningText ?? "")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(.red, in: Circle())
            }
            .labelStyle(.titleAndIcon)
        }
        // No header: a warning card that appears only in YOLO reads as a
        // consequence of the choice above, not as another setting.
    }

    // MARK: Secondary folders

    private var foldersSection: some View {
        Section {
            if folders.folders.isEmpty {
                Text("还没有附加文件夹")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(folders.folders) { folder in
                    HStack(spacing: 12) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(.blue, in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(folder.name)
                                .font(.body)
                                .foregroundStyle(.primary)
                            Text(folder.displayPath)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 3)
                }
                .onDelete { folders.detach(id: folders.folders[$0].id) }
            }

            Button {
                showFolderPicker = true
            } label: {
                Label("附加文件夹…", systemImage: "plus")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.blue)
            }
        } header: {
            SettingsSectionHeader(title: "附加文件夹", symbol: "folder.badge.plus", tint: .blue)
        } footer: {
            Text("从「文件」App 选择目录，AI 就能读写它。附加的目录只开放读写，不会自动加载里面的规则和技能。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: The three folder concepts

    /// A reference card, not a setting: the three "folder" words get mixed up
    /// constantly, and the difference is exactly what decides whether attaching
    /// a repo changes the agent's behaviour.
    private var folderConceptsSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                conceptRow(
                    symbol: "hammer.fill",
                    tint: .gray,
                    term: "Workspace / 项目根目录",
                    detail: "当前打开的项目文件夹。沙箱默认只允许在这个范围内写。"
                )
                conceptRow(
                    symbol: "folder.badge.gearshape",
                    tint: .blue,
                    term: "附加文件夹",
                    detail: "挂进来的其他目录，只能读写，不自动加载规则和技能。"
                )
                conceptRow(
                    symbol: "text.document.fill",
                    tint: .orange,
                    term: "AGENTS.md",
                    detail: "放在文件夹里的项目指令文件，AI 进目录会自动读取，里面写规范、禁改文件、命令等。"
                )
            }
            .padding(.vertical, 6)
        } header: {
            SettingsSectionHeader(title: "容易混的三个「文件夹」", symbol: "questionmark.folder.fill", tint: .orange)
        } footer: {
            Text("想挂多个目录一起用，就是附加文件夹；指当前项目边界，就是 Workspace；指文件夹里的规则文件，就是 AGENTS.md。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func conceptRow(symbol: String, tint: Color, term: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(tint, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(term)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Helpers

    private func accent(for mode: AgentPermissionMode) -> Color {
        switch mode {
        case .plan: return .indigo
        case .act:  return .blue
        case .yolo: return .red       // danger colour only, never a mode name
        }
    }

    private func handleFolderPick(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else {
                attachError = "没有选择任何文件夹。"
                return
            }
            // The picker hands over a security-scoped URL; the store takes the
            // scope from here and calls stop itself.
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if folders.attach(url) == nil {
                attachError = "这个文件夹无法被记住（可能是 iCloud 占位文件，还没下载到本机）。请先在「文件」App 里把它下载下来，再附加。"
            }
        case .failure(let error):
            attachError = error.localizedDescription
        }
    }
}

/// Tinted-glyph section header, matching the icon treatment the rest of
/// Settings uses for section leads.
struct SettingsSectionHeader: View {
    let title: String
    let symbol: String
    let tint: Color

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(tint, in: Circle())
            Text(title)
                .font(.subheadline.weight(.semibold))
        }
    }
}