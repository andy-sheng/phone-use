# 开发指南

从源码运行、测试和打包 PhoneUse。目录职责、分层约定和协作规则见 [AGENTS.md](../AGENTS.md)，平台实现细节见 [平台隔离与视频流](DevicePlatforms.md)。

## 环境要求

- Apple silicon Mac，macOS 15 或更新版本
- Xcode（Swift 6.0 工具链，代码使用 Swift 5 语言模式）
- Python 3.13
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)：仅在生成 Xcode 工程或打包时需要
- Git LFS

Android 支持使用独立的 Android SDK Platform-Tools，无需安装 Android Studio。

## 获取源码

仓库使用 Git LFS 管理测试图片等二进制资源。克隆后执行：

```sh
git lfs install --local
git lfs pull
```

已有自定义 Git hooks 时，把 LFS hooks 接入现有调用链，不要用 `--force` 覆盖。

## 准备依赖

```sh
PYTHON=python3.13 scripts/setup-dev.sh
```

脚本会创建守护进程的虚拟环境，下载并校验固定版本的 ADB 和 scrcpy，并准备 PhoneUse 专用的 Node.js 和官方 Chrome DevTools MCP。下载的资源放在 `.build/`，不提交到 Git。再次运行会校验并复用缓存，只有缺失或依赖变化时才重新下载。

### ADB

ADB 来自 Google 官方的 macOS Platform-Tools，缓存 ZIP 和解压后的工具位于 `.build/android/`。只需单独准备 ADB 时：

```sh
python3.13 scripts/prepare-android-tools.py --download
```

版本、下载地址、ZIP 和解压文件的 SHA-256、上游校验来源及许可证信息记录在 `scripts/android-assets.json`。缓存不完整时会从已校验的 ZIP 重建或重新下载；下载文件校验失败会停止，不使用未验证的文件。只提取运行 ADB 必需的 `adb`、`lib64/libc++.dylib`、原始 `NOTICE.txt` 和 `source.properties`。

离线机器可先从清单中的官方地址获取同一版本 ZIP，再导入（同样校验 SHA-256）：

```sh
python3.13 scripts/prepare-android-tools.py --archive /path/to/platform-tools_r37.0.1-darwin.zip
```

运行时优先使用 PATH、Android SDK 或 Homebrew 中已有的 ADB，找不到时使用 `.build/android/platform-tools/adb`，无需修改 PATH。`DEVICEHUB_ADB=/absolute/path/to/adb` 可显式指定其他工具。

更新资源时，同步更新清单中的版本、哈希、来源和许可证，不要绕过校验。

## 运行

```sh
swift run phone-use-app
```

应用会启动并管理自己的设备守护进程。应用运行后可以使用 CLI：

```sh
swift build --product phone-use
.build/debug/phone-use list
.build/debug/phone-use --device android:SERIAL screenshot .build/android.png
.build/debug/phone-use serve 8765
```

MCP 服务的产品名为 `phone-use-mcp`。在 SwiftPM 构建中，它默认在后台启动同一构建目录下的 `phone-use-app`，也可以用 `DEVICEHUB_APP` 指定要启动的 `.app` 或可执行文件。

## 测试

```sh
# Swift 共享库及应用连接逻辑
swift test

# Python 守护进程
PYTHONPATH=Daemon .venv-daemon/bin/python -m unittest discover -s Daemon/tests -v
```

在沙箱中运行 Swift 时，可按需设置 `CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-module-cache"`、`SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/swift-module-cache"`，并为 SwiftPM 加上 `--cache-path .build/swift-cache --config-path .build/swift-config --security-path .build/swift-security`。

离线单元测试和识图回放通过不代表真机操作已经验证。

## 打包

```sh
scripts/build-app.sh   # 输出 dist/PhoneUse.app
```

Xcode 工程由 `project.yml` 通过 XcodeGen 生成，名称为 `phone-use.xcodeproj`，scheme 为 `phone-use`。`dist/PhoneUse.app` 包含 Python 运行时、CLI、MCP 服务、设备守护进程、独立 ADB 和网页调试运行时，使用者无需安装 Android Studio 或自行下载 ADB。

| 入口 | SwiftPM 产品 | 应用包内位置 |
| --- | --- | --- |
| 原生应用 | `phone-use-app` | `Contents/MacOS/phone-use` |
| 命令行 | `phone-use` | `Contents/Helpers/phone-use` |
| MCP 服务 | `phone-use-mcp` | `Contents/Helpers/phone-use-mcp` |

打包前先完成依赖准备。Release 构建在编译前检查 Android 资源，打包阶段只校验、复制已准备的固定版本并签名，不联网下载；缺少已准备的 scrcpy 资源时构建失败。ADB、所需动态库及上游许可证位于 `Contents/Resources/android/platform-tools/`。

如需打包自定义版本的 ADB，可显式设置 `DEVICEHUB_ADB`。此时使用指定工具及其相邻的 `lib64/`、`NOTICE.txt`、`source.properties`，不应用固定版本校验。

## iPhone 与 iPad 远程前端

远程前端的源码在 `Sources/PhoneUseMobile`，只依赖 `PhoneUseRemote`，Xcode scheme 为 `phone-use-ios`：

```sh
xcodegen generate
xcodebuild -project phone-use.xcodeproj -scheme phone-use-ios \
  -destination 'generic/platform=iOS Simulator' build
```

安装到 iPhone 或 iPad：在 Xcode 中打开工程，为 `phone-use-ios` target 选择开发团队后运行。协议和实现见 [iPhone 远程访问](RemoteAccess.md)。

## 发布

正式应用通过 Sparkle 检查并安装更新，安装包、更新 ZIP 和签名清单随本仓库的 [GitHub Release](https://github.com/andy-sheng/phone-use/releases) 发布。推送 `vMAJOR.MINOR.PATCH` 标签会触发 GitHub Actions 完成测试、签名、公证和发布。首次配置、密钥管理与验证步骤见 [自动更新与发布](AutomaticUpdates.md)。
