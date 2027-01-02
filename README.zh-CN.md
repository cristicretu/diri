<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/hero-s.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/hero-m.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/hero.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/readme/hero-s.svg">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/hero-m.svg">
  <img align="top" src="docs/images/readme/hero.svg" alt="每个 Agent 都同样流畅。七条彩色线条沿页面落下，勾勒出 Diri 图标的字母 d 并继续向下延伸。">
</picture>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/start-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/start.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/start-s.svg">
  <img align="left" src="docs/images/readme/start.svg" alt="">
</picture>

# Diri

把原版 Claude Code、Codex、Gemini 以及另外 18 个编程 Agent 装进同一个原生客户端里，直接使用你自己的账号。支持 **macOS、Linux 和 Windows**，免费且开源。

[Website](https://diri.sh) · [Docs](https://diri.sh/docs/) · [Guides](https://diri.sh/guides/) · [What's new](https://diri.sh/whats-new/)

[English](README.md) · [日本語](README.ja.md) · **中文** · [한국어](README.ko.md)

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/install-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/install.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/install-s.svg">
  <img align="left" src="docs/images/readme/install.svg" alt="">
</picture>
<picture>
  <source media="(max-width: 1279px)" srcset="docs/images/readme/none.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/install-out.svg#still">
  <img align="right" src="docs/images/readme/install-out.svg" alt="">
</picture>

## 安装

[Mac](https://diri.sh)（macOS 14 及以上）

`brew install --cask diri`

[Linux](https://github.com/cristicretu/diri/releases/latest)（AppImage 或 `.deb`）

[NixOS](#build-it)（x86_64）：`nix run github:cristicretu/diri`

[Windows](https://github.com/cristicretu/diri/releases/latest)（SignPath 签名安装包）

[iPhone 测试版](https://testflight.apple.com/join/82BeaW5c)（TestFlight，iOS 17 及以上）

[快速开始](https://diri.sh/docs/quickstart/)

[自行编译](#build-it)

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/page-s.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/page-m.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/page.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/readme/page-s.svg">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/page-m.svg">
  <img align="right" src="docs/images/readme/page.svg" alt="">
</picture>

Mac 版同时支持 Apple Silicon 与 Intel；Linux 版需要 glibc 2.35 及以上（支持 x86_64 和 arm64）；Windows 版支持 x86_64。

## 原生对话与真实终端并排工作

在对话视图里，Agent 的每一步操作都在同一位置按页展开：读了哪些文件、改了什么、跑了哪些测试，最后一页是结论。在同一个对话里直接输入 `@Codex`，就能让另一个 Agent 复查 Claude 刚做的改动。

习惯用命令行的话，也可以直接开真实 PTY 终端按原来的方式跑 Claude Code 或 Codex，并与对话分屏并排。如果你之前用过 **T3 Code**、**herdr** 或 **Rex**，Diri 支持只读导入它们的现有对话和窗格，不修改原应用的任何数据。

<br clear="all">

<a href="https://diri.sh/docs/chats/">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/pages-s.webp">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/pages.webp">
    <source type="image/avif" media="(max-width: 543px)" srcset="docs/images/readme/pages-s.avif">
    <source type="image/avif" srcset="docs/images/readme/pages.avif">
    <img align="top" width="100%" src="docs/images/readme/pages.webp" alt="Mac 上的 Diri 界面。询问导出为何超时后，Claude 读取两个文件、修改其中一个、运行 42 个测试并在同一区域给出结论。">
  </picture>
</a>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/team-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/team.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/team-s.svg">
  <img align="right" src="docs/images/readme/team.svg" alt="">
</picture>

## Agent 启动 Agent

主对话可以通过 [MCP](https://diri.sh/docs/mcp/) 把大任务拆给多个子 Agent，等待它们完成并汇总审查。子 Agent 遇到需要你决定的问题时，会直接汇报到你当前所在的父对话里。

<br clear="all">

<a href="https://diri.sh/guides/agent-teams/">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/family-s.webp">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/family.webp">
    <source type="image/avif" media="(max-width: 543px)" srcset="docs/images/readme/family-s.avif">
    <source type="image/avif" srcset="docs/images/readme/family.avif">
    <img align="top" width="100%" src="docs/images/readme/family.webp" alt="一个主对话拉起搜索、同步、设置和导入四个子对话，设置子对话的问题直接出现在主对话中等待回答。">
  </picture>
</a>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/speed-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/speed.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/speed-s.svg">
  <img align="right" src="docs/images/readme/speed.svg" alt="">
</picture>

## 80 ms 冷启，常驻无负担

打开应用到首帧显示只需 80 ms，切换对话 32 ms，按键上屏 25 ms，长对话滚动稳定在 120 fps。所有数据均在 Apple M4 Max（120 Hz 屏幕）上[实测记录](diri-odin/docs/bench.md)。

<br clear="all">

<a href="diri-odin/docs/bench.md">
  <picture>
    <source media="(max-width: 543px)" srcset="docs/images/readme/fast-s.svg">
    <img align="top" width="100%" src="docs/images/readme/fast.svg" alt="应用启动 80 ms、打开对话 32 ms、按键上屏 25 ms、滚动单帧耗时 8.3 ms。">
  </picture>
</a>

| 指标 | 实测结果（M4 Max，120 Hz） |
| --- | --- |
| 进程启动到首帧上屏 | 80 ms（70–85 ms） |
| 打开对话（首帧） | 32 ms（20–32 ms） |
| 按键到屏幕上屏（p95） | 25 ms |
| 2,000 条消息／5 路并发流式输出滚动 | 120 fps（8.33 ms / 帧） |
| 静置内存占用（1600×1000） | GUI 114 MB / 客户端+守护进程 138 MB |
| 每增加一个会话线程 | 0.73 MB |
| 静置 CPU 占用 | 0.14%（单核） |
| 异常崩溃／断网恢复 | 自动续跑（`kill -9` 约 2 秒后恢复，断网重连后继续） |

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/away-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/away.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/away-s.svg">
  <img align="right" src="docs/images/readme/away.svg" alt="">
</picture>

## 离开工位也能继续

电脑在桌面上继续跑，你可以直接[用 iPhone](https://diri.sh/docs/iphone/) 批准命令、回复追问或发起新任务。连接走你自己的 [Tailscale](https://tailscale.com) 组网，不经过第三方中继服务器。

<br clear="all">

<a href="https://diri.sh/guides/iphone/">
  <picture>
    <source media="(max-width: 543px)" srcset="docs/images/readme/phone-s.webp">
    <img align="top" width="100%" src="docs/images/readme/phone.webp" alt="iPhone 上收到来自 Codex 的确认问题：深色模式下哪些图片需要降低亮度。">
  </picture>
</a>

<picture>
  <source media="(max-width: 1279px)" srcset="docs/images/readme/none.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/more.svg#still">
  <img align="right" src="docs/images/readme/more.svg" alt="">
</picture>

## 更多功能

- **[随时退出或更新，不中断任务](https://diri.sh/docs/sessions/)：** Agent 运行在常驻后台守护进程中，关闭窗口或热切换更新重启客户端都不会打断正在执行的工作。
- **[定时任务与外部触发](https://diri.sh/docs/scheduled-tasks/)：** 直接输入 `every weekday at 9, check CI` 即可创建计划任务；支持由 Slack、GitHub、Linear、Sentry 或 Vercel 触发 Agent，甚至按时唤醒休眠中的 Mac。
- **[Git worktree 与内联 Diff 审查](https://diri.sh/docs/worktrees/)：** 为单个会话分配独立的 Git worktree，在对话旁直接查看改动 Diff；合并后自动清理 worktree。
- **[Computer Use（Mac）](https://diri.sh/docs/computer-use/)：** 让 Agent 在后台点击、输入并操作其他 Mac 应用，支持实时查看每一步并拖动进度回看。
- **[画布总览](https://diri.sh/docs/sessions/)：** 双指捏合或按 `⌥⌘-`，按项目平铺查看所有会话；放大任意卡片即可直接看到实时对话和终端画面。
- **[共享笔记](https://diri.sh/docs/notes/)：** 方案只写一遍，多个 Agent 可以直接读取并在完成后逐项勾选。
- **[远程 SSH 主机](https://diri.sh/docs/remote-hosts/)：** 通过 SSH 在远程服务器上运行 Agent，或把本地运行中的会话连同分支、未提交改动和完整上下文一起迁移过去。
- **[沙箱插件](https://diri.sh/docs/plugins/)：** 基于 QuickJS-NG 独立沙箱进程运行自定义标签页、技能和 MCP 服务，插件卡死也不会影响主窗口帧率（[实现文档](diri-odin/docs/plugins.md)）。
- **[全局历史检索](https://diri.sh/docs/sessions/)：** `⌘F` 搜索对话或终端全部滚动历史，`⌘Y` 按时间找回过往会话。

原生支持包括 Cursor、GitHub Copilot、OpenCode、Pi、Amp、Qwen Code 和 Kimi Code 在内的 [21 个 Agent](https://diri.sh/agents/)，其余 CLI 工具也能直接在内置终端里运行。

<a id="build-it"></a>

## 自行编译

- **桌面端：** 位于 [`diri-odin/`](diri-odin/)，使用 Odin 编写（macOS 用 Metal，Linux 用 OpenGL ES，Windows 用 Direct3D 11）。在目录内分别执行 `./build.sh`（macOS）、`./build_linux.sh`（Linux）或 `./build_windows.ps1`（Windows）。
- **Nix：** 在 x86_64 Linux 上可执行 `nix build` 编译，或用 `nix develop` 进入包含 `./build_linux.sh` 依赖的开发环境。非 NixOS 发行版需配合 [nixGL](https://github.com/nix-community/nixGL) 加载图形驱动。
- **iPhone 端：** 位于 [`ios/`](ios/)，使用 Swift 编写，详见[编译说明](ios/README.md#build)。
- **官网与文档：** 位于 [`website/`](website/)，执行 `npm run dev` 启动本地预览。

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/sponsors-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/sponsors.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/sponsors-s.svg">
  <img align="right" src="docs/images/readme/sponsors.svg" alt="">
</picture>

## 赞助商

<a href="https://browser302.com/?ref=diri" rel="sponsored"><img align="absmiddle" width="40" height="40" src="docs/images/readme/sponsors/browser302.svg" alt=""></a>&nbsp; <a href="https://browser302.com/?ref=diri" rel="sponsored"><b>Browser302</b></a>

面向 AI Agent 的云端浏览器。

<br clear="all">

<picture>
  <source media="(max-width: 1279px)" srcset="docs/images/readme/none.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/solo.svg#still">
  <img align="right" src="docs/images/readme/solo.svg" alt="">
</picture>

Diri 是个人项目，由我开发和维护，也得到了贡献者的帮助。它是免费的，赞助能支持我继续做下去。如果你或你的公司在使用 Diri，欢迎[赞助](https://github.com/sponsors/cristicretu)。

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/end-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/end.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/end-s.svg">
  <img align="right" src="docs/images/readme/end.svg" alt="">
</picture>

## 参与贡献

[贡献指南](CONTRIBUTING.md)

[提交 Bug](https://github.com/cristicretu/diri/issues/new?template=bug_report.yml)

[参与讨论](https://github.com/cristicretu/diri/discussions)

[路线图](ROADMAP.md)

[隐私政策](PRIVACY.md)

[安全说明](SECURITY.md)

[开源协议](LICENSE)

<br clear="all">

## Code signing policy

Free code signing provided by [SignPath.io](https://signpath.io), certificate by [SignPath Foundation](https://signpath.org).

- **Committers and reviewers:** [@cristicretu](https://github.com/cristicretu)
- **Approvers:** [@cristicretu](https://github.com/cristicretu)
- **Privacy policy:** See [PRIVACY.md](PRIVACY.md).

欢迎提交缺陷修复、改进文档或适配新的编程 Agent。

Copyright 2026 Cristian Crețu and the Diri contributors. Licensed under [AGPL-3.0](LICENSE), with [notices](NOTICE).
