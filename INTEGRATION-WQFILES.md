# OpenMinis × WQ Files 组合版交付文档

> 产物：本目录 = OpenMinis 完整副本（不含 `.git`）+ WQ Files 核心移植 + `apple-wqfiles` 原生 Offload + 分级授权层。
> 组合日期：2026-12-09。只做了文件复制、新代码编写与静态校验；**未运行 WQ 的任何脚本、未构建 iOS 工程**（本机为 Linux，无 Xcode）。

---

## 1. 组合了什么

### 1.1 WQ 核心移植 → `src/ios/WQFilesCore/`

从 `kolbicz/WQFiles`（浅克隆，2026-12-09）原样复制、未改逻辑，许可证见该目录 `LICENSE-WQFiles`（GPL-3.0-or-later），来源与耦合说明见该目录 `VENDORED.md`。

- 参与编译（已加入 pbxproj Sources）：`WQAccess.m`、`WQCore.m`、`WQLaunchServices.m`、`WQLocalization.m`、`WQScanTask.m`、`WQArchive.m`、`WQHealth.m`
- 纯头文件：`WQAccessSafety.h`、`WQAppsSupport.h`、`WQScanJournal.h` 及各 `.h`
- **只加引用、未加入编译**：`WQApps.m`（单体文件，与 `WQUI/WQDir/WQSharing/WQShortcuts` 等 UI 层耦合，无法在不改原逻辑下剥离；桥的 `apps` 子命令改用 `WQLaunchServices` 的 `wq_ls_container_paths()` 实现，不依赖它）
- 仅为解析 `#import` 而复制的 UI 头文件（不链接）：`WQDir.h`、`WQSharing.h`、`WQShortcuts.h`、`WQUI.h`
- 未搬：WQ 的全部 UI、编辑器/查看器、主题、WebServer、Shortcuts App Intents

### 1.2 新写桥接模块 → `src/ios/NativeOffloads/`

按 Minis 现有 Offload 的真实模式编写（对照 `ClipboardOffload`）：`.h` 声明 `wqfiles_offload_register()`；`.m` 用 `native_offload_add_handler("apple-wqfiles", handler)` 注册、`noff_ensure_guest_stub("/usr/local/bin/apple-wqfiles")` 建客户机桩，handler 签名与 `NativeOffloadUtils` 的 JSON 信封/错误码完全沿用现有约定。

- `WQFilesOffload.h/.m`：子命令 `apps / list / read / size / create / write / delete`
  - `create` 是盲写：目标已存在直接拒绝，不回读、不返回哈希
  - `write` 用 `wq_file_version` + `wq_write_if_unchanged` 做乐观并发（写前 WQ 自带备份）
  - `delete` 走授权层时必然得到「需要逐次确认」，shell 侧直接拒绝执行，删除须在 App UI 里确认
  - 备份存储区与受保护路径（`wq_is_backup_storage_path` / `wq_is_protected_folder`）硬拒绝，任何授权不能覆盖
  - 路径必须为绝对路径且不含 `..`
- 授权注入点：`WQFilesOffload.h` 定义可注入回调 `WQFilesAuthorizationHandler`（block）与 `wqfiles_offload_set_authorization_handler()`；**任何 `wq_*` 调用之前**都先经它查询，未安装任何 handler 时默认全拒绝（fail-closed）。
- `WQFilesOffloadBridge.swift`：照 `SessionsOffloadBridge` 的 `@objc` 同步入口模式，把 ObjC 的查询转发给 Swift 授权层；`installAuthorizationHandler()` 调 `wqfiles_offload_install_swift_bridge()` 完成安装。

### 1.3 新写授权层 → `src/ios/Agent/Offload/WQGrantManager.swift`

实现分析文档 §3 模型：

- `WQAccessLevel`：`none / readOnly / writeOnly / readWrite / full`
- `WQOperation`：`list / read / measure / create / blindWrite / overwrite / copyIn / moveIn / rename / delete / purge / backup / restore`
- `WQAccessPolicy.operations(allowedBy:)`：纯函数映射；**只写 = 仅 `create + blindWrite`**，不含读、覆盖、删除
- `WQGrant`：`scopeKind`（`containerType / bundle / appGroup / pathPrefix`）+ `scopeValue` + `level` + `sessionId`（nil = 持久授权）+ `expiresAt` + `grantedAt`，Codable
- 匹配：最具体范围优先（pathPrefix > bundle/appGroup > containerType，同级长值优先），过期与他人会话的授权不参与
- `delete / purge / restore` 标 `requiresPerActionConfirmation`：即使 `full` 授权也只返回 `.needsConfirmation`，永不静默放行
- 存储：持久授权 UserDefaults + Codable JSON（key `wqfiles.grants.v1`）；会话授权仅内存，`resetSessionGrants(for:)` 清除
- 审计：`WQAuditEntry` 只记时间/会话/操作/bundle/路径/结论，**不记文件内容**，内存环形保留 500 条 + `AppLogger` 输出（前缀 `wq-bridge:`）
- 入口：`check(operation, bundleId, containerType, path, sessionId) -> WQAuthorizationDecision`（`.allowed / .denied / .needsConfirmation`）

### 1.4 登记与注册（改动现有文件，均在组合版内）

| 文件 | 改动 |
|---|---|
| `src/ios/Agent/Offload/OffloadPermissionManager.swift` | `allCommands` 新增一条 `apple-wqfiles`（Privacy 类，`showInSettings: true`），其他条目未动 |
| `src/ios/iSH/ISHKernel.m` | 新增 `#import "WQFilesOffload.h"` 与启动序列里的 `wqfiles_offload_register();`（紧跟 `clipboard_offload_register();`） |
| `src/ios/MinisApp-Bridging-Header.h` | 新增 `#import "WQFilesOffload.h"`（供 Swift 调 `wqfiles_offload_install_swift_bridge()`） |
| `src/ios/Minis.xcodeproj/project.pbxproj` | 见 §4；改前备份在 `project.pbxproj.bak` |

### 1.5 目录结构（新增部分）

```
src/ios/
├── WQFilesCore/            # WQ 核心（vendored, GPL-3.0-or-later）
│   ├── WQAccess.*  WQCore.*  WQLaunchServices.*  WQLocalization.*
│   ├── WQScanTask.*  WQArchive.*  WQHealth.*  WQApps.*（未编译）
│   ├── *.h（纯头与 UI 头占位）  LICENSE-WQFiles  VENDORED.md
├── NativeOffloads/
│   ├── WQFilesOffload.h/.m          # apple-wqfiles 分发与授权门
│   └── WQFilesOffloadBridge.swift   # ObjC→Swift 授权桥
└── Agent/Offload/
    └── WQGrantManager.swift         # 分级授权（Grant）模型与存储
```

---

## 2. 授权模型怎么用

1. 总开关：设置 → 权限里 `apple-wqfiles` 沿用 Minis 三档（Bypass / Ask Once / Not Allowed）——这是第一道闸。
2. 细粒度授权：在代码里（后续接设置 UI）向 `WQGrantManager.shared.addGrant(...)` 添加授权，例如：
   - 某 App 只读：`scopeKind: .bundle, scopeValue: "com.example.app", level: .readOnly`
   - 某目录只写（盲写）：`scopeKind: .pathPrefix, scopeValue: "/private/var/mobile/Containers/Data/Application/<UUID>/Documents/Inbox", level: .writeOnly`
   - 本会话读写：同上加 `sessionId: <当前会话>`，会话结束调 `resetSessionGrants(for:)` 清除。
3. Agent 调用：`apple-wqfiles list <path> --session <id>` 等；每次调用在原生分发点当场校验（不信任 shell 层的命令名匹配，防 `sh -c` 类绕过）。
4. 撤销：`revokeGrant(id:)` / `revokeAllGrants()`；删除类操作永远需要 App 内逐次确认。

---

## 3. Linux 升级：Alpine 3.21 → 3.24.4

Minis 的 Linux 是两层：**模拟内核**与**客户机系统**，本次只升级客户机系统。

- **内核层保留不换**：`OpenMinis/ish-arm64`（ish-app/ish 的 ARM64 分支）已是 iOS 上最新的真 Linux 内核模拟路线。没有可嵌入的替代品：UTM 是独立的虚拟机 App、a-Shell 不是真 Linux 内核模拟，两者都无法嵌入本 App 替代 iSH，且一旦替换，全部 `native_offload` 分发（`deps/ish/kernel/native_offload.c` 的 handler 注册机制，本组合版的 `apple-wqfiles` 也依赖它）将全部失效。
- **客户机层升级 Alpine**：
  - `deps/prepare_alpine_rootfs.sh`（iOS）：默认版本 `3.21` → **`3.24`**；`ALPINE_MINOR` 原硬编码 `"0"`，改为可配置——第二个参数或环境变量 `ALPINE_MINOR` 覆盖，默认 **`4`**，即默认拉取 **3.24.4**；脚本帮助文本中写死的 3.21 示例已同步更新。`/etc/apk/repositories` 原本就用变量拼版本，未动。
  - `scripts/prepare_android_sandbox.sh`（Android）：`ALPINE_VERSION` `3.21` → **`3.24`**，`ALPINE_RELEASE` `3.21.3` → **`3.24.4`**，仅改版本变量。
  - 目标镜像：官方镜像站 `alpine-minirootfs-3.24.4-aarch64.tar.gz`（2026-11-05 发布）。原 3.21.x 已过支持期。
  - 本次只改了脚本文本，**未运行**这两个脚本，rootfs 尚未实际重新生成。
- **⚠️ 风险（发版前必须正视）**：`deps/aot/README.md` 记录，AOT 客户机模块是从 **Alpine 3.21 的包录制**的（openssh 9.9_p2-r0、python3 3.12.14-r0 等）。升级到 3.24.4 后 Python、OpenSSH 等包版本变化，AOT 模块可能需要**重新录制/验证**。CI 构建能过 ≠ 运行时全兼容；**必须完成真机回归（至少覆盖 AOT 模块涉及的 python3 / openssh 场景与全部 apple-\* offload）后，才能发正式 Release**，在此之前只发测试版。`deps/aot/README.md` 中的 3.21 字样是历史录制记录，有意保留未改。

---

## 4. Xcode 工程（pbxproj）改动

成功修改（备份：`src/ios/Minis.xcodeproj/project.pbxproj.bak`）。沿用工程既有的短 ID 风格，新增 ID 前缀 `WQ7000*`：

- PBXFileReference：新模块 4 个文件 + WQFilesCore 全部 29 个文件
- PBXBuildFile + 主 App 的 PBXSourcesBuildPhase：`WQFilesOffload.m`、`WQFilesOffloadBridge.swift`、`WQGrantManager.swift`、`WQAccess.m`、`WQArchive.m`、`WQCore.m`、`WQHealth.m`、`WQLaunchServices.m`、`WQLocalization.m`、`WQScanTask.m`
- PBXGroup：NativeOffloads 组加 3 个新文件；Offload 组加 `WQGrantManager.swift`；新建 `WQFilesCore` 组并挂到主组下
- `WQApps.m` 只加了 FileReference 与组引用，**未加入 Sources**（UI 耦合，见 §1.1）

---

## 5. 静态校验结果（2026-12-09，本机执行）

| 检查 | 结果 |
|---|---|
| WQ 核心 `#import "WQ*.h"` 解析 | ✅ 复制的 `.m/.h` 引用的全部 WQ 头文件都能在 `WQFilesCore/` 内找到 |
| `WQFilesOffload.m` 的本地头引用 | ✅ `WQFilesOffload.h`、`NativeOffloadUtils.h`、`WQAccess.h`、`WQLaunchServices.h` 均在工程内；`kernel/native_offload.h` 来自 `deps/ish` 子模块（与其他所有 Offload 相同，该子模块未拉取，见 §6） |
| 新 Swift 文件括号配平 | ✅ `WQGrantManager.swift`、`WQFilesOffloadBridge.swift` 的 `{}`/`()`/`[]` 均配平；本机无 `swiftc`，**未做 `swiftc -parse` 与类型检查** |
| pbxproj 括号配平与引用次数 | ✅ `{}`、`()` 均配平；每个参与编译的新文件在工程中出现 6 处（BuildFile/FileReference/Group/Sources 等），`WQApps.m` 3 处（无 Sources，符合预期） |
| Alpine 版本自查 | ✅ 两个准备脚本中已无写死的 3.21 默认值；`3.24 / 3.24.4` 落点齐全；`deps/aot/README.md` 的历史 3.21 记录未动 |
| 注册点自查 | ✅ `ISHKernel.m` 含 import 与 `wqfiles_offload_register();`；`OffloadPermissionManager.allCommands` 含 `apple-wqfiles`；桥接头含 `WQFilesOffload.h` |

---

## 6. 已完成 / 未完成清单

### 已完成
- [x] OpenMinis 完整副本（不含 `.git`）作为组合版底本
- [x] WQ 核心依赖闭包复制 + `LICENSE-WQFiles` + `VENDORED.md`
- [x] `WQFilesOffload.h/.m` + `WQFilesOffloadBridge.swift`（含可注入授权回调、fail-closed 默认）
- [x] `WQGrantManager.swift` 授权层（五档 × 范围 × 时效、盲写、危险操作逐次确认、审计）
- [x] `OffloadPermissionManager` 注册 `apple-wqfiles`；`ISHKernel` 注册 handler；桥接头登记
- [x] pbxproj 安全修改（有备份、括号配平）
- [x] Alpine 3.21 → 3.24.4（iOS/Android 两个准备脚本）
- [x] 静态校验（见 §5）

### 未完成 / 待办（需要在 Mac + Xcode + 真机上做）
- [ ] **iSH 内核注册表**：`native_offload_add_handler` 本体在 `deps/ish/kernel/native_offload.c`，该子模块（`deps/ish` → `OpenMinis/ish-arm64`）在浅克隆里是空目录，未拉取。本组合版不需要改它（注册 API 已存在且其他 Offload 都在用），但构建前必须先补齐子模块：`git submodule update --init deps/ish`（在有 `.git` 的完整克隆里操作）。
- [ ] **安装授权 handler 的调用点**：需要在 App 启动路径调用一次 `WQFilesOffloadBridge.installAuthorizationHandler()`（建议放在 MinisApp 启动或 ISHKernel boot 的 Swift 可达处）。未安装时模块 fail-closed（全部拒绝），不会误放行，但功能不可用。
- [ ] **授权授予 UI**：设置页目前只有命令级三档；Grant 的增删/列表 UI（按 App 分组、改档、撤销）尚未接，当前只能代码调用 `WQGrantManager`。
- [ ] **`WQApps.m` 的去留**：若需要 WQ 的备份/恢复 UI 级能力，二选一：连同 `WQUI.m`、`WQSharing.m`、`WQTrash.m` 等 UI 源文件继续 vendor；或维持现状（不编译）。
- [ ] **Xcode 构建验证**：本机无 Xcode/swiftc，新 Swift/ObjC 代码未经编译器验证；重点检查：Swift 经桥接头调用 C 函数 `wqfiles_offload_install_swift_bridge()`、`Minis-Swift.h` 中 `WQFilesOffloadBridge` 的生成方法名（`checkAuthorizationWithOperation:bundleId:path:sessionId:`）、`WQGrantManager` 与 `AppLogger` 的可见性。
- [ ] **真机验证**：worse_query 健康检查（能否打开样本容器）、首次全量 inode 扫描必须先经用户确认（WQ 原策略）、令牌缓存目录与 Minis 其他同 Group 扩展的隔离。
- [ ] **系统上限**：Apple 已在 **iOS 27.3 beta 2** 封堵 worse_query，该版本起本模块不可用（应做启动检查并明确提示）；支持范围 iOS 26 – 27.3 beta 1。
- [ ] **分发方式**：合并版含沙盒外访问技术，**只能自签/侧载，不能上 App Store**；正式版 Minis 应以编译开关隔离本模块。
- [ ] **Alpine 3.24.4 运行时回归**：重新生成 rootfs 后验证 AOT 模块（python3/openssh 等），必要时按 `deps/aot/README.md` 流程重新录制；回归通过前不要发正式 Release（见 §3）。

---

## 7. 在 Xcode 里还需要做的事（清单）

1. 用完整克隆补齐子模块（尤其 `deps/ish`），或把本组合版文件覆盖回完整克隆后打开 `src/ios/Minis.xcodeproj`。
2. 确认 `WQFilesCore` 组、`WQFilesOffload.*`、`WQGrantManager.swift` 都在 MinisApp target 下（pbxproj 已加；若 Xcode 提示文件找不到，检查组路径 `path = WQFilesCore` 相对 `src/ios/`）。
3. 在 App 启动路径加一行 `WQFilesOffloadBridge.installAuthorizationHandler()`。
4. 先构建一次，按 §6 的重点检查项逐个修编译错误。
5. 真机（iOS 26 – 27.3 beta 1）跑通：`apple-wqfiles apps` → 给某个 App 加只读 Grant → `list/read` → 试只写盲写 → 确认 delete 被拒绝并提示需 App 内确认。
6. 重新运行 `deps/prepare_alpine_rootfs.sh` 生成 3.24.4 rootfs 并做 AOT 回归后，再考虑发版。

---

## 8. OpenMinis-Plus 合并待办（2026-12-09 对比）

组合版底本是上游 OpenMinis `main`，而发布目标 `yoyo520956/OpenMinis-Plus` 是基于 v1.16.0 的增强分支。为避免上游版本覆盖掉 Plus 的自有改动，发布前把组合版改过的 6 个同名文件与 Plus `main` 逐一做了三方对比（Plus 版 / 上游底本 / 组合版），结论如下：

| 文件 | Plus 版与上游底本 | 处置 |
|---|---|---|
| `src/ios/Agent/Offload/OffloadPermissionManager.swift` | 逐字节一致 | ✅ 可直接用组合版覆盖（仅多 `apple-wqfiles` 一条注册） |
| `src/ios/iSH/ISHKernel.m` | 逐字节一致 | ✅ 可直接用组合版覆盖（仅多 import + 注册调用两行） |
| `src/ios/MinisApp-Bridging-Header.h` | 逐字节一致 | ✅ 可直接用组合版覆盖（仅多一行 import） |
| `deps/prepare_alpine_rootfs.sh` | 逐字节一致 | ✅ 可直接用组合版覆盖（Alpine 3.21 → 3.24.4） |
| `scripts/prepare_android_sandbox.sh` | 逐字节一致 | ✅ 可直接用组合版覆盖（3.21.3 → 3.24.4） |
| `src/ios/Minis.xcodeproj/project.pbxproj` | **差异明显，禁止覆盖** | ⚠️ 只推新增源文件，pbxproj 按下方清单手工移植 |

### 8.1 pbxproj 为什么不能覆盖、要怎么移植

Plus 的 pbxproj = 上游底本 + Plus 自有功能的工程注册，包括：`PMD*`（Agent 权限模式：AgentPermissionMode / ToolClassification / PermissionModeStore / ToolApprovalSheet / AgentPermissionsSettingsView）、`OCF*`（OpenCodeFreeProvider）、`E5*` 系列（DiffEngine / DiffReviewSheet / FileChangeReviewer、Mermaid 渲染、Git / Todo / WebSearch / Formatter 工具、PersistentShellSession）、`SNP*`（SnapshotManager）；另外 Plus 版还从 Resources 构建阶段移除了一项 `E5LC00003 /* Localizable.xcstrings in Resources */`。若用组合版 pbxproj 覆盖，这些注册会全部丢失，Plus 的功能将从工程里脱落、构建直接缺文件。

正确做法：在 **Plus 版 pbxproj** 上移植组合版的新增条目（ID 前缀 `WQ7000*`，与 Plus 的 `PMD/OCF/E5/SNP` 前缀不冲突）：

- **PBXBuildFile** 新增 10 条：`WQ7000102`（WQFilesOffload.m）、`WQ7000103`（WQFilesOffloadBridge.swift）、`WQ7000121`（WQGrantManager.swift）、`WQ7000302`（WQAccess.m）、`WQ7000308`（WQArchive.m）、`WQ7000310`（WQCore.m）、`WQ7000314`（WQHealth.m）、`WQ7000316`（WQLaunchServices.m）、`WQ7000318`（WQLocalization.m）、`WQ7000322`（WQScanTask.m）
- **PBXFileReference** 新增：`WQ7000011–13`（WQFilesOffload.h/.m、WQFilesOffloadBridge.swift）、`WQ7000021`（WQGrantManager.swift）、`WQ7000201–232`（WQFilesCore 全部 29 个文件，含未编译的 `WQApps.m` = `WQ7000204`）
- **PBXGroup**：NativeOffloads 组加 3 个 WQFilesOffload 文件；Agent/Offload 组加 `WQGrantManager.swift`；新建 `WQFilesCore` 组（path = WQFilesCore）挂到 `src/ios` 主组下，children 为上述 29 个文件
- **PBXSourcesBuildPhase**（主 App target）：加入上述 10 条 PBXBuildFile

移植时可对照组合版 pbxproj 里搜 `WQ7000` 的全部出现位置逐块搬运。在移植完成之前，推到 Plus 分支上的 WQ 源文件只是 vendored 文件、**不参与编译**，分支构建结果与 Plus main 完全一致，不会把现有功能弄坏。

### 8.2 工作流（build-ipa.yml）

Plus `main` 上**已有一份** `.github/workflows/build-ipa.yml`（未签名 IPA 的完整流程：Xcode 选择、Go 1.25.5 固定、原生依赖顺序构建、无签名 archive、打包并上传 artifact；目前仅 `workflow_dispatch` 手动触发，runs-on 为自有 runner 标签 `xcode-27`）。`wqfiles-integration` 分支会继承它；待办只是在该文件上做增量更新，而不是新建：

- `on:` 增加 `push: branches: [wqfiles-integration]`（注意其文件头注释提醒的 macOS 分钟成本）
- 增加可选 release job：仅当 `workflow_dispatch` 的 `release` 输入为 true 时运行，下载构建产物、改名为 `Minis-WQFiles-unsigned.ipa`，挂到 tag `wqfiles-v0.1.0` 的 Release

### 8.3 发布状态

2026-12-09 首次尝试发布时，Muse 的 GitHub App 对 `yoyo520956/OpenMinis-Plus` 建分支被 GitHub 拒绝（`POST /git/refs: 403 Resource not accessible by integration`），分支 `wqfiles-integration` 尚未创建、文件尚未推送、`main` 未做任何改动。需要在 GitHub 的 App 安装设置里确认该仓库已勾选给 Muse 应用且具备 Contents 写权限，恢复后按 §8 的处置表继续即可。
