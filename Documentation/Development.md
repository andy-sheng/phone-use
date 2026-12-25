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

运行时优先使用 PATH、Android SDK 或 Homebrew 中已有的 ADB，找不到时使用 `.build/android/platform-tools/adb`，无需修改 PATH。`PHONEUSE_ADB=/absolute/path/to/adb` 可显式指定其他工具。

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

MCP 服务的产品名为 `phone-use-mcp`。在 SwiftPM 构建中，它默认在后台启动同一构建目录下的 `phone-use-app`，也可以用 `PHONEUSE_APP` 指定要启动的 `.app` 或可执行文件。

## 测试

```sh
# Swift 共享库及应用连接逻辑
swift test

# Python 守护进程
PYTHONPATH=Daemon .venv-daemon/bin/python -m unittest discover -s Daemon/tests -v
```

在沙箱中运行 Swift 时，可按需设置 `CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-module-cache"`、`SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/swift-module-cache"`，并为 SwiftPM 加上 `--cache-path .build/swift-cache --config-path .build/swift-config --security-path .build/swift-security`。

离线单元测试和识图回放通过不代表真机操作已经验证。

推送到 `main` 或提交 PR 时，GitHub Actions 的 [CI](../.github/workflows/ci.yml) 会运行上面的 Swift 与 Python 测试、`scripts/tests`，以及 Android 远程前端的单元测试和 Debug 构建；只改动文档时不运行。与 Mac 端的[互通测试](#android-远程前端)仍需在本机执行。

## 界面文字与本地化

应用跟随系统语言：简体中文显示中文，其他语言显示英文。源码中一律写英文，中文放在翻译表里：

| 位置 | 写法 | 中文 |
| --- | --- | --- |
| Swift 界面与错误信息 | `L("Record Screen")`，英文原文即 key | 所在模块的 `Resources/zh-Hans.lproj/Localizable.strings`（iOS 在 `Mobile/iOS/zh-Hans.lproj`） |
| 英文单复数 | 同上 | 单复数形式写在 `en.lproj/Localizable.stringsdict` |
| 守护进程等 Python 消息 | 直接写英文 | `PhoneUseKit` 的 `Daemon.strings`、应用的 `NetworkDebug.strings` |
| Android 界面 | `stringResource(R.string.…)`，Composable 之外用 `string(R.string.…)` | `res/values-b+zh+Hans/strings.xml` |
| Android `remote` 模块 | `localized("English", "中文")` | 同一处 |
| Web 预览页 | `t('English')` | `WebPreviewPage.swift` 中的 `chinese` 表 |

- `L` 会按地区格式化数字（如 62,487）。端口、配对码、坐标等不是数量的值先转成字符串：`L("Port \(String(port))")`。
- CLI 输出、MCP 工具说明和只给 AI 助手看的信息保持英文，不加 `L`。
- Mac 发给手机的提示使用 Mac 的语言。
- 新增资源文件后需要重新运行 `xcodegen generate`。

`scripts/check-localization.py` 检查缺少的翻译、没有包 `L` 的界面文字、多余的条目和不一致的占位符，也包含在 `scripts/tests` 中：

```sh
python3 scripts/check-localization.py
```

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

如需打包自定义版本的 ADB，可显式设置 `PHONEUSE_ADB`。此时使用指定工具及其相邻的 `lib64/`、`NOTICE.txt`、`source.properties`，不应用固定版本校验。

## iPhone 与 iPad 远程前端

远程前端都在 `Mobile/` 下：`Mobile/iOS` 是 iPhone 与 iPad 版，`Mobile/Android` 是 Android 版（见下一节）。

iPhone 与 iPad 版只依赖 `PhoneUseRemote`，Xcode scheme 为 `phone-use-ios`：

```sh
xcodegen generate
xcodebuild -project phone-use.xcodeproj -scheme phone-use-ios \
  -destination 'generic/platform=iOS Simulator' build
```

安装到 iPhone 或 iPad：在 Xcode 中打开工程，为 `phone-use-ios` target 选择开发团队后运行。协议和实现见 [iPhone 远程访问](RemoteAccess.md)。

## Android 远程前端

`Mobile/Android` 是同一远程前端的 Android 版本（Jetpack Compose），独立的 Gradle 工程：

| 模块 | 职责 |
| --- | --- |
| `remote` | 纯 Kotlin/JVM 的远程协议客户端：帧格式、消息编解码、配对与 TLS-PSK（Bouncy Castle），对应 `PhoneUseRemote` 的客户端部分 |
| `app` | 应用 `cn.andysheng.phoneuse.mobile`：局域网发现（NSD）、Keystore 保存配对密钥、MediaCodec 解码画面与声音、Compose 界面 |
| `interop` | Swift 测试服务端，直接编译 `Sources/PhoneUseRemote`，用 Mac 端真实代码验证 Android 客户端 |

需要 JDK 17 和 Android SDK（platform 36）。SDK 不在默认位置时设置 `ANDROID_HOME`，或在 `Mobile/Android/local.properties` 写入 `sdk.dir`。构建输出放在 `.build/android-client/`。

```sh
cd Mobile/Android
./gradlew :remote:test                       # 协议单元测试与 Swift 编码向量比对
./gradlew :app:assembleDebug                 # .build/android-client/app/outputs/apk/debug/
./gradlew :app:assembleRelease :app:lintDebug
```

与 Mac 端真实协议代码的互通测试（配对、错误配对码、换密钥、多地址竞速、全部会话消息）：

```sh
Mobile/Android/interop/run.sh test      # 启动测试服务端并运行 RemoteInteropTest
Mobile/Android/interop/run.sh vectors   # PhoneUseRemote 的编码变化后，重新生成 Swift 编码向量
```

在模拟器或手机上试用应用时，可以让测试服务端推送一段 H.264 画面，再在应用中用“输入 IP 地址配对…”连接（Android 模拟器访问本机用 `10.0.2.2`），端口和配对码写在 `.build/android-client/interop/window.txt`：

```sh
ffmpeg -f lavfi -i testsrc2=size=540x1168:rate=30 -t 12 -c:v libx264 -profile:v baseline \
  -pix_fmt yuv420p -g 30 -bf 0 -x264-params repeat-headers=1:slices=1 -f h264 .build/clip.h264
INTEROP_VIDEO=$PWD/.build/clip.h264 INTEROP_VIDEO_SIZE=540x1168 Mobile/Android/interop/run.sh serve
```

Android 版只通过局域网（或 VPN 地址）连接，暂不支持 iPhone 版的 USB 连接；其余功能与 iPhone 版一致。录屏在 `app` 的 `media/` 下：单台设备直接封装收到的 H.264，多台设备由 OpenGL 合成后重新编码。

## 发布

正式应用通过 Sparkle 检查并安装更新，安装包、更新 ZIP 和签名清单随本仓库的 [GitHub Release](https://github.com/andy-sheng/phone-use/releases) 发布。推送 `vMAJOR.MINOR.PATCH` 标签会触发 GitHub Actions 完成测试、签名、公证和发布。首次配置、密钥管理与验证步骤见 [自动更新与发布](AutomaticUpdates.md)。
