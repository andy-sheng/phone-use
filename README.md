# PhoneUse

[![最新版本](https://img.shields.io/github/v/release/andy-sheng/phone-use?label=release&logo=github)](https://github.com/andy-sheng/phone-use/releases/latest)
[![CI](https://github.com/andy-sheng/phone-use/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/andy-sheng/phone-use/actions/workflows/ci.yml)
[![发布构建](https://github.com/andy-sheng/phone-use/actions/workflows/release.yml/badge.svg)](https://github.com/andy-sheng/phone-use/actions/workflows/release.yml)
[![许可证](https://img.shields.io/badge/license-LGPL--3.0--or--later-blue)](#许可证)
[![系统要求](https://img.shields.io/badge/macOS-15%2B%20Apple%20silicon-000000?logo=apple)](#安装)
[![支持的设备](https://img.shields.io/badge/devices-iOS%20%7C%20Android-3DDC84)](#支持的设备)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](Package.swift)
[![MCP](https://img.shields.io/badge/MCP-compatible-8A2BE2?logo=modelcontextprotocol&logoColor=white)](Documentation/MCP.md)

在 Mac 上连接、预览和操作 iPhone、iPad、Android 设备与 iOS 模拟器。PhoneUse 既是给人用的原生应用，也通过 MCP 服务和命令行，把同一套设备能力交给 Claude Code、Codex、Cursor 等 AI 代理。

<p align="center">
  <img src="Documentation/Images/main-window.png" width="800" alt="PhoneUse 主窗口：中间是 iOS 模拟器的实时画面，顶部提示 Claude Code 正在使用这台设备，右侧是外观、动态字体、模拟定位等设备设置">
</p>

- **实时画面，不轮询截图**：画面直接来自 USB 视频、scrcpy、iOS 镜像或模拟器帧缓冲，可用鼠标点按、滑动，用 Mac 键盘输入。
- **一套界面覆盖三类设备**：iPhone / iPad 真机（USB、Wi-Fi 或 VPN）、iOS 模拟器、Android 真机与模拟器，共用设备列表、预览和 MCP 工具。
- **为 AI 代理设计**：设置页一键接入常见客户端；多个 agent 可以同时使用一台设备，界面实时显示谁在操作、调用了什么，你随时可以接手。
- **开箱即用**：应用内置 ADB、Python 运行时、CLI 和 MCP 服务，无需安装 Android Studio。

## 功能

- **设备**：[USB 与无线配对](Documentation/UserGuide.md#iphone--ipad-无线连接)、[经 Tailscale 远程连接](Documentation/UserGuide.md#远程连接tailscale)、[创建、休眠与恢复 iOS 模拟器](Documentation/UserGuide.md#ios-模拟器)、[启动与管理 Android 模拟器](Documentation/UserGuide.md#android-模拟器)
- **预览与操作**：[键盘输入、旋转、切换屏幕尺寸](Documentation/UserGuide.md#预览与操作)、[多台设备同屏](Documentation/UserGuide.md#同屏多台设备一起显示)、录屏、[浏览器中预览和控制](Documentation/UserGuide.md#本地-web-视频预览)（H.264 / WebCodecs，目标 60 fps）
- **AI 代理**：[读取 UI 树、截图、点按、输入、录屏](Documentation/MCP.md#工具)、[调试 iPhone 和 Android 上的网页](Documentation/MCP.md#调试-iphone-上的网页)、[iOS 无障碍检查](Documentation/MCP.md#ios-真机无障碍测试)
- **开发调试**：[模拟定位与 GPX 回放](Documentation/UserGuide.md#模拟位置地图选点与-gpx)、[真机抓包与整机弱网](Documentation/UserGuide.md#iphone-和-ipad-网络)、[模拟器网络限速](Documentation/UserGuide.md#模拟器网络请求与限速)、[性能面板](Documentation/UserGuide.md#设备性能)、[查看和写入设备剪贴板](Documentation/UserGuide.md#设备剪贴板)、[崩溃报告与设备日志](Documentation/UserGuide.md#崩溃报告与设备日志)、[安装应用](Documentation/UserGuide.md#安装应用)、[在 Finder 中浏览应用沙箱](Documentation/UserGuide.md#应用沙箱文件)、模拟器 9:41 状态栏 / 深链 / 推送
- **远程操控**：[在 iPhone 和 iPad 上查看并操作 Mac 连接的设备](Documentation/UserGuide.md#iphone-与-ipad-远程控制)，支持多设备同屏、画中画和录屏

## 支持的设备

| 设备 | 连接方式 | 准备工作 |
| --- | --- | --- |
| iPhone / iPad 真机 | USB、Wi-Fi、Tailscale 等 VPN | 在设备上信任这台 Mac。首次不插线配对需要 iOS / iPadOS 27 及开发者模式 |
| iOS / iPadOS 模拟器 | 本机 | 安装并选中 Xcode |
| Android 真机与模拟器 | ADB | 启用 USB 调试并授权这台 Mac |

部分功能只在特定平台可用，详见 [使用指南](Documentation/UserGuide.md)。

## 安装

需要 Apple silicon Mac，macOS 15 或更新版本。从 [Releases](https://github.com/andy-sheng/phone-use/releases/latest) 下载 `phone-use-<版本>-arm64.dmg`，把 PhoneUse 拖入「应用程序」。之后可通过菜单中的「检查更新…」自动更新。

## 快速上手

1. **连接设备**：用数据线连接 iPhone 或 Android 设备，并在设备上信任这台 Mac；无线配对 iPhone 时从侧栏「+」选择「配对附近设备…」。模拟器会自动出现在列表中。
2. **开始预览**：在侧栏选中设备，点击画面中央的「连接」。
3. **接入 AI 助手**：打开「设置 › AI 助手」（⌘,），为已安装的客户端一键添加 PhoneUse。

### 常用技巧

- 在设备画面上点击文本框后，可以直接用 Mac 键盘输入；中文请在设备端切换到拼音输入法。
- <kbd>⇧</kbd><kbd>⌘</kbd><kbd>H</kbd> 回到主屏幕，<kbd>⌘</kbd><kbd>S</kbd> 截图到桌面，<kbd>⇧</kbd><kbd>⌘</kbd><kbd>R</kbd> 录屏。
- <kbd>⇧</kbd><kbd>⌘</kbd><kbd>M</kbd> 切换小窗，只显示设备屏幕，小窗中按 <kbd>⌥</kbd><kbd>⌘</kbd><kbd>0</kbd> 在旁边打开 agent 的调用记录；工具栏的图钉按钮让窗口保持在最前面，与小窗各自开关，一边写代码一边看设备。
- 在侧栏 <kbd>⌘</kbd>-点按可把多台设备加入同一画面：统一比例排列，拖动标题栏移动、拖动边缘缩放，「整理布局」（<kbd>⌘</kbd><kbd>0</kbd>）按数量重新排列；小窗中它们排成一行。
- <kbd>⌘</kbd><kbd>0</kbd> 适合窗口，<kbd>⌘</kbd><kbd>1</kbd> 实际大小，<kbd>⌘</kbd><kbd>+</kbd> / <kbd>⌘</kbd><kbd>-</kbd> 缩放（多台设备时只缩放正在控制的那台）。
- 右键旋转按钮可选择向左或向右旋转；工具栏的屏幕尺寸按钮可临时切换为其他机型的尺寸（iOS 27 模拟器与 Android）。
- 截图前在「设备设置 › 模拟器工具」中点「设为 9:41」，得到干净的状态栏。

## 连接 AI 助手

<p align="center">
  <img src="Documentation/Images/agent-call-log.png" width="800" alt="Claude Code 通过 MCP 打开模拟器的设置应用：顶部横幅显示 Claude Code 正在使用设备，右侧调用记录依次列出 launch_app、describe_ui 和 tap">
</p>

MCP 服务无需先打开应用，首次调用时会在后台启动 PhoneUse。默认提供 `list_devices`、`select_device`、`connect_device`、`release_device`、`describe_ui`、`screenshot` 六个常用工具，其他操作通过 `search_tools` 检索、`run_tool` 调用。agent 操作设备时，画面顶部会显示是谁在用，右侧「调用记录」列出每次调用的参数、耗时和结果。

「设置 › AI 助手」会检测本机安装的 Claude Code、Codex、Cursor、Antigravity、CodeBuddy 和 WorkBuddy，一键添加或更新配置：

<p align="center">
  <img src="Documentation/Images/ai-assistant-settings.png" width="480" alt="PhoneUse 设置中的 AI 助手页：逐行列出本机的 AI 助手，Claude Code、Codex 和 Cursor 已添加，Antigravity 等可点击「添加」；下方是 MCP 服务路径和 JSON 配置">
</p>

手动配置时，把 MCP 服务的绝对路径作为启动命令（以安装在 `/Applications` 为例）：

<details>
<summary>Claude Code</summary>

```sh
claude mcp add -s user phone-use -- /Applications/PhoneUse.app/Contents/Helpers/phone-use-mcp
```

</details>

<details>
<summary>Codex</summary>

```sh
codex mcp add phone-use -- /Applications/PhoneUse.app/Contents/Helpers/phone-use-mcp
```

</details>

<details>
<summary>Claude Desktop、Cursor 等使用 JSON 配置的客户端</summary>

```json
{
  "mcpServers": {
    "phone-use": { "command": "/Applications/PhoneUse.app/Contents/Helpers/phone-use-mcp" }
  }
}
```

</details>

工具清单、坐标约定和多 agent 协作见 [MCP 文档](Documentation/MCP.md)。

## 开发调试

<p align="center">
  <img src="Documentation/Images/gpx-route.png" width="640" alt="地图选点与 GPX 窗口：西湖边的一条步行轨迹，标出起点、终点和当前位置，左侧显示轨迹长度、时长和播放进度">
</p>

在「设备设置」中可以模拟定位：在地图上选点，或打开 GPX 文件按记录时间或固定速度回放，设备得到的定位带速度和方向，健身类应用也能识别为在移动；在中国大陆选点时自动换算 GCJ-02 地图偏移。其他工具包括真机抓包与整机弱网、模拟器网络限速、性能面板、安装应用和浏览应用沙箱，用法见 [使用指南](Documentation/UserGuide.md)。

## 命令行

CLI 位于 `/Applications/PhoneUse.app/Contents/Helpers/phone-use`，使用前需要先运行 PhoneUse：

```sh
alias phone-use=/Applications/PhoneUse.app/Contents/Helpers/phone-use

phone-use list                                   # 列出设备
phone-use --device android:SERIAL screenshot shot.png
phone-use --device <设备> tap 0.5 0.5            # 归一化坐标
phone-use --device <设备> install app.ipa        # 也支持 .apk、模拟器 .app 或下载链接
phone-use serve 8765                             # 在 http://127.0.0.1:8765/ 打开网页预览
```

不带参数运行可查看全部命令。

## 文档

- [使用指南](Documentation/UserGuide.md)：设备连接、预览、远程控制以及各项调试工具的用法
- [MCP 操作约定](Documentation/MCP.md)：MCP 工具、坐标与 UI 树、网页调试、多 agent 协作
- [iPhone 远程访问](Documentation/RemoteAccess.md)：iOS 远程前端的协议、配对、视频与限制
- [开发指南](Documentation/Development.md)：从源码运行、测试和打包
- [平台隔离与视频流](Documentation/DevicePlatforms.md)：各平台的连接、输入和视频实现
- [自动更新与发布](Documentation/AutomaticUpdates.md)：Sparkle 更新与发布流程

## 从源码构建

需要 Apple silicon Mac、macOS 15+、Xcode、Python 3.13 和 Git LFS，打包还需要 XcodeGen。

```sh
git lfs install --local && git lfs pull
PYTHON=python3.13 scripts/setup-dev.sh   # 准备守护进程环境，下载并校验 ADB、scrcpy 等固定版本资源
swift run phone-use-app                  # 运行应用
swift test                               # 运行 Swift 测试
scripts/build-app.sh                     # 打包到 dist/PhoneUse.app
```

| 路径 | 内容 |
| --- | --- |
| `Sources/PhoneUseKit`、`Sources/PhoneUseUI`、`Sources/PhoneUseRemote` | 设备 framework：连接、输入、屏幕流、共享界面和远程协议 |
| `Daemon/devicehubd` | Python 设备守护进程 |
| `Sources/PhoneUseApp` | macOS 应用 |
| `Mobile/iOS`、`Mobile/Android` | iPhone / iPad 与 Android 远程前端 |
| `Sources/PhoneUseCLI` | `phone-use` 命令行 |
| `Sources/PhoneUseMCP`、`Sources/PhoneUseMCPServer` | MCP 工具与 `phone-use-mcp` 服务 |

依赖准备、离线导入 ADB、测试和打包细节见 [开发指南](Documentation/Development.md)，分层约定见 [AGENTS.md](AGENTS.md)。

## 反馈问题

遇到连接、截图或超时问题时，在应用中选择 **帮助 → 导出诊断日志…**，把 ZIP 连同发生时间、连接方式（USB / Wi-Fi）和操作步骤一起提交到 [Issues](https://github.com/andy-sheng/phone-use/issues)。诊断包不包含截图、配对凭据或环境变量，导出不会自动发送任何数据，详见 [诊断日志](Documentation/UserGuide.md#诊断日志)。

## 许可证

Copyright © 2026 andysheng

PhoneUse 以 [GNU LGPL v3.0 或更高版本](COPYING.LESSER) 发布。LGPL v3 是在 [GNU GPL v3](COPYING) 之上附加的许可，两份文本合起来才是完整条款。

设备守护进程 `Daemon/devicehubd` 使用了以 GPL-3.0-or-later 发布的 [pymobiledevice3](https://github.com/doronz88/pymobiledevice3)，分发守护进程连同其依赖时整体适用 GPL v3。应用包中的其他第三方组件（Sparkle、Node.js、Android Platform-Tools、scrcpy server 等）保留各自的许可证，许可证文件随应用一起分发。
