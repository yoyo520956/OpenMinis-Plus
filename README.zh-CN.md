# OpenMinis 增强版（OpenMinis 中文 / Minis-Plus）

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![平台](https://img.shields.io/badge/%E5%B9%B3%E5%8F%B0-iOS-orange.svg)](#%E4%BB%8E%E6%BA%90%E4%BB%A3%E7%A0%81%E6%9E%84%E5%BB%BA)
[![版本](https://img.shields.io/badge/%E7%89%88%E6%9C%AC-1.16.0-brightgreen.svg)](#%E7%89%88%E6%9C%AC%E8%AF%B4%E6%98%8E)
[![Features](https://img.shields.io/badge/Agent%20%E5%B7%A5%E5%85%B7-%2B9-ff69b4.svg)](#%E6%9C%AC%E7%89%88%E6%9B%B4%E6%96%B0%E4%BA%86%E4%BB%80%E4%B9%88)

[English](README.md) · **中文**

**你的私有、纯端侧 AI Agent。**

OpenMinis 把 Claude、GPT、Gemini 等主流模型带进原生 iOS 体验，并给他们一台
真正能用的电脑：跑在本机上的完整 Linux shell、浏览器自动化、可扩展技能、
跨会话持久记忆，以及深度系统集成。

它免费，且完全开源。

**我们相信，在 AI 时代，技术设计和代码不再是一个产品的护城河。最好的 Agent
来自与使用它的人之间的紧密反馈闭环——他们的期待与反馈，才是一个产品不断
收敛的方向。**

官方网站：**[openminis.app](https://openminis.app)**

---

## 这是什么

本仓库是 [OpenMinis/OpenMinis](https://github.com/OpenMinis/OpenMinis) 的
**增强分支**：在保持官方全部能力不变的前提下，移植并实现了开源编码 Agent
[opencode](https://github.com/sst/opencode) 中的 9 项 Agent 能力，并把它们接进
Minis 自己的工具体系。

- 上游是 GPLv3，本仓库同样以 GPLv3 发布，继承其署名与传染性要求；
- 官方原版仍在持续更新，**建议以官方仓库为准**，本仓库的价值主要在「实验性
  Agent 能力」这一层；
- 版本号承接上游 `1.15`，本版为 **`1.16.0`**。

> 状态说明：本仓库的 9 项改动未在本地编译（作者设备上无 Xcode），已配置
> GitHub Actions 云端构建流水线用于验证，见
> [云端构建](#%E4%BA%91%E7%AB%AF%E8%87%AA%E5%8A%A8%E6%9E%84%E5%BB%BA)。首次构建
> 失败时，请查看 Actions 日志中的 `xcodebuild` 报错。

---

## 本版更新了什么

以下为 `1.15` → `1.16.0` 的全部新增内容。它们都遵循同一个原则：
**要么真正解决问题，要么宁可不做**——所以每项都带上了诚实的能力边界说明。

| 模块 | 能力 | 说明 |
|---|---|---|
| **规划** | `todo_write` 规划工具 | 任务分解 + 进度跟踪，**同时只允许一个 `in_progress`**，避免 Agent 同时声明在做多件事。 |
| **上下文** | instruction-discovery | 自动读取工作区里的 `AGENTS.md` / `CLAUDE.md` 并注入系统提示词——项目级规则不用每次手喂。 |
| **版本** | `git` 只读工具集 | `status` / `diff` / `log` / `show` / `branch` 五个**只读**动词；写操作一律拒绝并指向 `shell_execute`。 |
| **检索** | `web_search` 内置搜索 | Tavily / Exa 双后端，API Key 走 Keychain **绝不出现在 shell 里**；无 Key 时不伪造结果。 |
| **渲染** | Mermaid 图表 | 代码块 ```mermaid 直接渲染成图。（LaTeX 数学公式官方早已支持。） |
| **格式化** | 编辑后自动 formatter | 写文件后自动跑 formatter；内置 JSON，其余扩展通过 `MINIS_FORMAT_<EXT>` 环境变量配置；失败不拖垮写入本身。 |
| **安全** | 文件快照 + 回滚 | 改文件**之前**把旧内容存进内容寻址 blob 池，长按文件工具胶囊可**逐块 accept/reject**。iOS 上没有 `git checkout .` 可退，这是被 Agent 改坏文件的唯一兜底。 |
| **审阅** | diff 逐块审阅 UI | 每个 hunk 单独 Keep / Revert；拒绝某块 = 精确行替换（不是重 diff、不是整文件回滚），所以「留一半好的、扔一半坏的」成立。 |
| **Shell** | `shell_session` 长驻 shell | 每个会话一个长驻 `sh`，`cd` / 环境变量 / 后台任务跨调用保留，可 `interrupt` 中断。 |

### 两处诚实的能力边界

以下限制是刻意留下的，已在源码注释中写明原因，不是遗漏：

1. **`shell_session` 不是真 PTY**：iSH 内核不实现 FIFO，executor 也没有 pty
   分配接口，内核唯一一个全局 pty 已被应用内 Terminal UI 独占。因此
   `vim` / `top` / `ssh` / 裸 REPL 不可用；长任务请在会话里 `cmd &` 后台化。
   解锁需要给 `ISHShellExecutor` 增加 pty 分配的 ObjC 接口。
2. **instruction-discovery 不扫描 iOS 挂载目录**（`/var/minis/mounts/*`）：解析
   挂载文件夹需要 MountedFoldersManager 的私有 URL 能力，留作后续接入。

---

## 它还能做什么

官方能力概览（本仓库全部保留）：

| | |
|---|---|
| **自带模型** | Claude、GPT、Gemini 等，用你自己的 API Key 或账号登录。 |
| **真 Linux shell** | 端侧运行沙盒化的 Alpine Linux——Agent 可以装包、跑脚本、操作真实文件。 |
| **设备集成** | Health、Calendar、Reminders、Contacts、HomeKit、蓝牙、剪贴板、媒体、闹钟等，作为工具暴露给 Agent。 |
| **浏览器自动化** | Agent 可以替你在网上浏览和操作。 |
| **技能与记忆** | 可扩展技能 + 跨会话持久记忆。 |
| **工作区** | 把工作拆成独立上下文，通过 `minis://workspace/` 寻址。 |
| **原生卸载** | 重活或平台相关的工作交给原生代码，而非沙盒。 |

几个大家实际在用的场景：

- **拍一张饭，记下营养** —— Minis 识别菜品、估算热量与三大营养素，写进 Apple Health。
- **被你的时间线叫醒** —— 快捷指令触发 Minis 抓取 X 时间线、总结、合成语音，作为闹钟播放。
- **把群聊变成待办** —— 拉取 Telegram 群消息，抽取 bug 与行动项、去重，归档进 Apple Reminders。
- **挂载你的 Obsidian 库** —— 调研、整理，并把 Markdown 笔记当普通工作区写回去。
- **把任何内容发进日历** —— 通过分享菜单把网页或消息发给 Minis，生成日历事件。

---

## 技能（Skills）

**技能**就是一个含 `SKILL.md` 的文件夹——指令，外加可选的脚本、参考和素材。
Agent 在请求命中时才按需加载它：元数据常驻上下文用于触发，正文与配套资源只在
真正用到时才加载。

Minis 有自己的工具体系，但它**不要求技能为它专门编写**：为 Claude、Codex、
OpenClaw 或 Hermes Agent 写的技能通常可以在 Minis 里直接跑。适配过 Minis 工具的
技能会跑得更好——它们能直接触达 Linux shell、设备集成和原生卸载。

**→ [OpenMinis/MinisSkills](https://github.com/OpenMinis/MinisSkills)**

---

## 媒体评价

> "the most impressive indie app I've seen in a while"
>
> — Federico Viticci，[**Open Minis Is the iOS Agent I Wish Siri AI Could Be**](https://www.macstories.net/reviews/open-minis-is-the-ios-agent-i-wish-siri-ai-could-be/)，MacStories（2026 年 7 月）

> "在很大程度上实现甚至局部超越了 Apple Intelligence"
>
> — 叶瀚，[**这可能是 iPhone 最强 Agent 软件，没有之一丨Open Minis 入门指南**](https://zhuanlan.zhihu.com/p/2045570157783807562)，知乎（2026 年 6 月）

> "可能是 iOS 端最强 AI Agent"
>
> — [**Open Minis：可能是 iOS 端最强 AI Agent**](https://www.appinn.com/open-minis/)，小众软件 Appinn（2026 年 3 月）

---

## 从源码构建

Minis 在 App 内打包了一个 Linux 沙盒，所以原生依赖（iOS 的 iSH、Android 的
PRoot、FFmpeg、LAME、rclone）和 Alpine rootfs 都是**从源码构建**，而不是提交
二进制。

**→ 完整首次构建指南见 [BUILDING.md](BUILDING.md)。** 简短版：

```sh
git clone --recurse-submodules https://github.com/OpenMinis/OpenMinis.git
cd OpenMinis

# iOS —— 需要 Go 1.25+ 和 Xcode 的 Metal Toolchain
#        （xcodebuild -downloadComponent MetalToolchain）
#        顺序有讲究：FFmpeg 链接到 LAME
./deps/build_lame.sh && ./deps/build_ffmpeg.sh
./deps/build_ish.sh && ./deps/prepare_alpine_rootfs.sh
./deps/build_rclone_ios.sh
open src/ios/Minis.xcodeproj
```

---

## 云端自动构建

本仓库带一个 GitHub Actions 工作流 `.github/workflows/build-ipa.yml`：
推送到 `main` 或在 Actions 页面手动触发即可在 macOS runner 上产出**未签名 IPA**。

- 未签名 IPA 只能装到签名者自己的设备上（free plan + 免费 Apple ID 的 7 天限制）；
- 需要公开仓库才能白拿 GitHub-hosted macOS runner；
- 产物在上传的 artifact 里，保留 14 天。

---

## 仓库结构

```
src/ios/          iOS App（Swift / SwiftUI）+ share、widget、file-provider 扩展
src/android/      Android App（Kotlin / Compose）+ JNI 原生代码
src/shared/       两个平台共享的资源
deps/             原生依赖构建脚本与内置源码
docs/specs/       架构与接口规范
scripts/          Rootfs 准备与开发者工具
```

新增 Agent 能力落在这些文件里（均为新增文件，未改动既有文件除接入点外）：

| 功能 | 文件 |
|---|---|
| 规划工具 | `src/ios/Agent/Chat/AIChatViewModel+TodoTools.swift` |
| 上下文发现 | `src/ios/Agent/Chat/AIChatViewModel+InstructionDiscovery.swift` |
| git 只读 | `src/ios/Agent/Chat/AIChatViewModel+GitTools.swift` |
| 内置搜索 | `src/ios/Agent/Chat/AIChatViewModel+WebSearchTools.swift` |
| Mermaid 渲染 | `src/ios/Views/Chat/MermaidDiagramRenderer.swift` 等 |
| 自动格式化 | `src/ios/Agent/Chat/AIChatViewModel+FormatterTools.swift` |
| 快照与回滚 | `src/ios/Agent/Snapshot/SnapshotManager.swift` |
| diff 审阅 | `src/ios/Agent/Chat/DiffEngine.swift`、`src/ios/Views/Chat/DiffReviewSheet.swift` |
| 长驻 shell | `src/ios/Agent/ISH/PersistentShellSession.swift` |

---

## 致谢

- 本项目源自 **[OpenMinis](https://github.com/OpenMinis/OpenMinis)**（GPLv3），
  所有设备集成、原生架构与产品形态均由其奠定；
- 移植思路来自 **[opencode](https://github.com/sst/opencode)** 的 Agent 能力设计；
- 本机 Linux 沙盒来自 **[iSH](https://github.com/ish-app/ish)**。

---

## 许可证

GNU GPL v3，见 [LICENSE](LICENSE)。第三方许可见
[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。

**关于再分发**：由于 GPLv3 的传染性，任何基于本项目的分发都必须同样以 GPLv3
提供完整对应源码，并保留原署名。

---

## 社区

- 上游官方仓库：**[OpenMinis/OpenMinis](https://github.com/OpenMinis/OpenMinis)**
- 上游技能库：**[OpenMinis/MinisSkills](https://github.com/OpenMinis/MinisSkills)**
- TestFlight 公测：**[join](https://testflight.apple.com/join/3BdkA5c3)**
- Android 最新 APK：**[releases](https://github.com/OpenMinis/OpenMinis/releases)**