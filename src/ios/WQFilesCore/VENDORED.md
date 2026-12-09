# Vendored: WQ Files core

本目录是从 **WQ Files** 移植（vendored）的核心源码，未改动原文件逻辑。

- 来源仓库：https://github.com/kolbicz/WQFiles （`kolbicz/WQFiles`）
- 获取方式：浅克隆（`git clone --depth 1`），克隆日期 **2026-12-09**；浅克隆未保留完整历史，源 commit 未记录（抓取时为仓库 `main` 分支最新）。
- 许可证：GPL-3.0-or-later，许可证全文见同目录 `LICENSE-WQFiles`。
- 与宿主 OpenMinis（GPLv3）许可证兼容。

## 复制的文件

核心闭包（`WQAccess` 的文件访问原语 + 容器枚举/标注）：

| 文件 | 说明 |
|---|---|
| `WQAccess.h` / `WQAccess.m` | 文件访问原语：`wq_grant`、`wq_list`、`wq_read`、`wq_write`、`wq_create_file`、`wq_delete`、`wq_enumerate`、`wq_measure_tree`、`wq_container_label` 等 |
| `WQAccessSafety.h` | 纯头文件的安全判定逻辑（被 `WQAccess.m` / `WQHealth.m` 引用） |
| `WQCore.h` / `WQCore.m` | 共享小工具（编辑状态、hex 解析、恢复计划） |
| `WQLaunchServices.h` / `WQLaunchServices.m` | 从 LaunchServices 数据库解析 App 名、bundle ID、容器路径、App Group |
| `WQLocalization.h` / `WQLocalization.m` | `WQAccess.m` / `WQLaunchServices.m` / `WQArchive.m` 的本地化字符串依赖 |
| `WQScanJournal.h` | 纯头文件（static inline）的扫描日志，被 `WQAccess.m` 引用 |
| `WQScanTask.h` / `WQScanTask.m` | 可恢复扫描任务，被 `WQApps.m` 引用 |
| `WQArchive.h` / `WQArchive.m` | ZIP 归档，被 `WQApps.m` 引用 |
| `WQHealth.h` / `WQHealth.m` | 启动健康检查，被 `WQApps.m` 引用 |
| `WQAppsSupport.h` | 纯头文件（static inline）的 App 备份/清单支持逻辑 |
| `WQApps.h` / `WQApps.m` | App 列表 UI + 备份/恢复 + `wq_shortcut_*` 实现（见下方耦合说明） |

仅复制了头文件（未复制 `.m`）的 UI 层依赖——只是为了让上面文件的 `#import` 能解析，**不参与链接**：

`WQDir.h`（文件夹浏览器 VC）、`WQSharing.h`（分享 UI）、`WQShortcuts.h`（快捷指令网关声明）、`WQUI.h`（通用 UI 工具）。

## 已知耦合（重要）

`WQApps.m` 是单体文件：它同时包含 App 列表 ViewController、备份/恢复逻辑和
`wq_shortcut_*` 函数，并 `#import` 了 `WQUI.h`、`WQDir.h`、`WQSharing.h`、
`WQShortcuts.h`。它**无法在不改原文件逻辑的前提下与 UI 层剥离**，因此：

- 本次移植原样复制，未做拆分。
- 新桥接模块 `WQFilesOffload` 的 `apps` 子命令**不依赖 `WQApps.m`**，而是使用
  `WQLaunchServices` 的 `wq_ls_container_paths()` + `wq_container_label()` +
  `wq_display_name()` 枚举容器。
- 若要在 Xcode 里把 `WQApps.m` 也加入编译，需要再二选一（待办，见
  `INTEGRATION-WQFILES.md`）：(a) 连同 `WQUI.m`、`WQSharing.m` 等 UI 源文件一起
  vendor 进来；或 (b) 在 Xcode 构建设置中把 `WQApps.m` 排除在编译之外
  （当前 pbxproj 处理方式即如此：只加引用、不加编译，见交付文档）。

## 未搬运的部分（有意不搬）

WQ 的 UI 全部未搬：`WQUI.m`、文件浏览器、Plist/Hex/SQLite 编辑器与查看器、
主题（`WQTheme`）、Wi-Fi 分享（`WQWebServer`）、快捷指令 App Intents
（`WQShortcuts.swift`）、缓存清理 UI（`WQCache`）、废纸篓 UI（`WQTrash`）等。
