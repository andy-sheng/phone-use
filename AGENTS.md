# 项目协作指南

本文件适用于整个仓库。修改前先阅读相关源码及目录文档，遵循现有实现约定。

## 项目与环境

本仓库独立维护以下代码：

- **PhoneUseKit framework**：设备发现、连接、输入、屏幕流、Python 守护进程和共享设备界面，不依赖任何应用。
- **phone-use**：面向开发者 / AI 代理的应用、CLI 和 stdio MCP 服务。

应用使用仓库内的 framework，启动并管理自己的守护进程。

- 开发环境：Apple silicon Mac、macOS 15+、Xcode、Python 3.13；生成 Xcode 工程需要 XcodeGen。
- Swift 工具版本为 6.0，代码语言模式为 Swift 5，以 `Package.swift` 和 `project.yml` 为准。
- Android 功能需要 ADB，可通过 `PHONEUSE_ADB` 指定路径。
- 主要文档：`README.md`、`Documentation/UserGuide.md`、`Documentation/Development.md`、`Documentation/DevicePlatforms.md`。

## 目录与边界

| 路径 | 层 | 职责 |
| --- | --- | --- |
| `Sources/PhoneUseKit/` | framework | 设备会话、平台连接适配器、屏幕流与共享画面流 `ScreenFeedCenter`、远程网关、守护进程客户端、`PhoneUseConfiguration` |
| `Sources/PhoneUseRemote/` | framework | macOS 与 iOS 共用的远程协议、TLS-PSK 传输、配对与客户端 / 服务端握手 |
| `Sources/PhoneUseUI/` | framework | 共享设备界面：设备列表、预览、输入、配对、`DeviceWorkspace`、守护进程启动 |
| `Daemon/devicehubd/` | framework | Python 设备发现、连接、worker 与 Android 视频生命周期 |
| `Sources/PhoneUseApp/` | phone-use | 应用、设备设置面板、MCP 宿主、iPhone 远程访问与自动更新 |
| `Mobile/iOS/` | phone-use | iOS 远程前端（`phone-use-ios`），只依赖 `PhoneUseRemote` |
| `Mobile/Android/` | phone-use | Android 远程前端（Jetpack Compose）；`remote` 模块是 `PhoneUseRemote` 客户端协议的 Kotlin 实现，`interop` 用 Mac 端源码做互通测试 |
| `Sources/PhoneUseCLI/` | phone-use | `phone-use` CLI |
| `Sources/PhoneUseMCP/`、`Sources/PhoneUseMCPServer/` | phone-use | MCP 工具与 `phone-use-mcp` 服务 |
| `Tests/`、`Daemon/tests/` | 各层 | Swift / Python 回归测试与必要的测试素材 |
| `scripts/`、`Support/` | 各层 | 环境准备、构建打包、应用权限与元数据 |

- 依赖方向只能是应用 → framework。framework 不引用 MCP、插件或 MaaFramework 相关代码。
  新增代码先判断所属层；可复用的设备能力放进 framework。
- 应用在启动时设置 `PhoneUseConfiguration.current`，守护进程和辅助进程通过 `PHONEUSE_HOME`、
  `PHONEUSE_LOG_DIR`、`PHONEUSE_DISPLAY_NAME` 继承同一身份。framework 内不写死应用名称或数据目录。

- App、CLI 和 MCP通过共享设备会话工作；iOS / Android 的连接、输入和视频实现保持分离。
- UI 屏幕模型不直接操作 ADB、CoreMediaIO 或视频 socket；平台准备与恢复由对应 provider 负责。
- MCP 等协议使用的 stdout 不得混入诊断文本；诊断信息走日志或 stderr。
- 应用名为 PhoneUse，标识为 `cn.andysheng.phoneuse`。CLI 与 MCP 使用 `phone-use` 名称；环境变量使用 `PHONEUSE_*` 前缀，数据与日志目录为 `~/Library/Application Support/PhoneUse`、`~/Library/Logs/PhoneUse`。不为旧名称 DeviceHub 保留兼容。

## 开发与构建

以下命令均从仓库根目录运行。优先复用现有虚拟环境和缓存；只有缺失或依赖发生变化时才重新准备。

```sh
# 首次准备；这些脚本可能下载依赖及固定版本的资源。
PYTHON=python3.13 scripts/setup-dev.sh

# 运行原生应用。
swift run phone-use-app

# 生成 Xcode 工程并打包至 dist/PhoneUse.app。
scripts/build-app.sh
```

- `project.yml` 是 Xcode 配置来源，用 XcodeGen 生成 `phone-use.xcodeproj`。发布包包含 CLI、MCP、设备守护进程与网页调试运行时。
- 构建、下载和测试输出放在 `.build/`，发布产物放在 `dist/`。
- `scripts/android-assets.json` 固定上游资源与哈希。
  更新资源时同步更新清单及来源/许可证，不绕过校验；Android Release 打包缺少已准备的 scrcpy 资产时应失败。

## 验证

代码修改完成后，必须主动执行与变更范围相符的构建、测试及必要检查；只有用户明确说“不用验证”或明确要求跳过对应检查时才可省略。不得以未被单独要求验证为由跳过，也不得把尚未执行的检查报告为通过。

按变更范围选择相关检查。文档或 Git 配置修改只需验证对应配置，无需完整打包。

```sh
# 共享库及应用连接逻辑的 SwiftPM 测试。
swift test

# Python 守护进程测试。
PYTHONPATH=Daemon .venv-daemon/bin/python -m unittest discover -s Daemon/tests -v

# Android 远程前端（JDK 17、Android SDK），以及与 PhoneUseRemote 源码的互通测试。
(cd Mobile/Android && ./gradlew :remote:test :app:assembleDebug)
Mobile/Android/interop/run.sh test
```

- 修改 `PhoneUseRemote` 的消息、编码或握手时，同步更新 `Mobile/Android/remote`，用 `Mobile/Android/interop/run.sh vectors`
  重新生成编码向量，并运行上面的 Android 检查。

- 沙箱内运行 Swift 时，按需使用 `CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-module-cache"`、
  `SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/swift-module-cache"`，以及 SwiftPM 的
  `--cache-path .build/swift-cache --config-path .build/swift-config --security-path .build/swift-security`。
- 优先增加能够复现实际行为问题的测试，不为低风险文档变更添加无意义测试。
- 区分离线单元测试、识图回放和真机验证；前两者通过不代表真机操作已经验证。
- 汇报实际执行的检查、结果及未覆盖的部分。

## Git 与大文件

- `.gitignore` 排除虚拟环境、构建缓存、生成工程、发布包、日志及本地配置；源码、资源清单、
  `Package.resolved`（如生成）、许可证和测试素材应保留在版本控制中。
- `.gitattributes` 将 PNG/JPEG/GIF/WebP/ICNS 图片、MP4/MOV 视频和 ONNX 模型交给 Git LFS；
  Swift、Python、JSON、SVG 等文本继续使用普通 Git。
- 首次克隆后运行 `git lfs install --local` 和 `git lfs pull`，确保测试图片是实际内容而非 LFS 指针。
- 已有自定义 Git hooks 时，将 LFS hooks 接入现有调用链，不使用 `--force` 覆盖它们。
- 下载生成的模型和 scrcpy 资源仍放在 `.build/`，不因启用 LFS 就提交缓存或发布包。
- 新增需要版本控制的二进制格式时更新 `.gitattributes`；提交前检查 `git lfs ls-files` 和 `git diff --check`。
- 对已跟踪资源启用 LFS 时，仅重新索引明确匹配的文件，并将 `.gitattributes` 与指针文件一起提交。
  不擅自改写历史、强推或提交无关改动。

## Tool execution preferences

- Use the existing sandbox permissions for routine reads, edits, builds, and tests. Request escalation only when a concrete capability is missing or a sandbox failure establishes the need; include that reason. Do not preemptively request unrestricted execution merely to avoid a possible retry. Preserve all applicable approval and security requirements.
- Keep build outputs, package caches, and temporary files inside the current workspace or already permitted temporary directories when the tool supports it. Reuse existing dependencies and caches before downloading or reinstalling them.
- Batch independent read-only inspections into one tool call and run them concurrently when supported. Keep privileged or mutating actions separate so their approval scope stays clear.
- Use resumable sessions for long-running commands. Poll according to their expected runtime, and distinguish an active background process from a blocked command.
- Keep tool output bounded: search first, read relevant ranges, and summarize large results. After a long task phase, preserve decisions, changed files, and remaining work in a concise checkpoint.
