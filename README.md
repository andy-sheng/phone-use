# phone-use

在 macOS 上连接、预览和操作 iPhone 与 Android 真机以及本机的 iOS 模拟器，提供原生应用、命令行和 MCP 服务。iOS 与 Android 的连接、输入和视频流分别实现，共用设备列表与预览界面。

本仓库维护 PhoneUse 应用、CLI、MCP 服务，以及它们使用的设备 framework 和守护进程。插件与任务宿主已迁至独立的 [Automation 仓库](https://github.com/andy-sheng/Automation)。

## 获取仓库资源

仓库使用 Git LFS 管理测试图片等二进制资源。安装 Git LFS 后，在克隆的仓库中执行：

```sh
git lfs install --local
git lfs pull
```

下载生成的 ADB 和 scrcpy 由下方的准备脚本写入 `.build/`，不提交到 Git。
项目协作、目录职责和测试命令见 [AGENTS.md](AGENTS.md)。

## 开发运行

需要 Apple silicon Mac、macOS 15 或更新版本、Xcode 和 Python 3.13。生成 Xcode 工程还需要 XcodeGen。Android 支持使用独立的 Android SDK Platform-Tools，无需安装 Android Studio；`setup-dev.sh` 会下载并校验固定版本的 ADB 和 scrcpy，并准备 PhoneUse 专用的 Node.js 和官方 Chrome DevTools MCP。发布版内置网页调试运行时。

```sh
scripts/setup-dev.sh
swift run phone-use-app
```

应用运行后，可以使用 CLI 操作已连接设备：

```sh
.build/debug/phone-use list
.build/debug/phone-use --device android:SERIAL screenshot .build/android.png
```

Android 设备需要启用 USB 调试并授权电脑；输入控制还可能需要厂商的 USB 调试安全设置。

在 PhoneUse 的设备预览中，支持方向控制的 iPhone、iPad、iOS 模拟器和 Android 设备会显示旋转按钮。点按可旋转 90°，右键可选择向左或向右旋转。精简窗口中从「设备操作」菜单切换。iOS 真机需要支持该设备方向控制的 Xcode。Android 通过 ADB 临时指定显示方向，退出预览后恢复原有的自动旋转或方向锁定设置。

预览工具栏的屏幕尺寸按钮可切换常见机型尺寸或输入自定义尺寸，查看界面在其他屏幕上的布局。iOS 模拟器（iOS 27 运行时与 Xcode 27）沿用 Xcode DeviceHub 的 Resize Mode：前台 App 移到可调整尺寸的窗口，单位为 points，App 可能把尺寸限制在自身支持的范围内，期间暂停旋转和折叠。Android 通过 `wm size` 临时改变显示分辨率，单位为像素。选择「恢复原始尺寸」、退出预览或断开设备后恢复。iOS 真机没有对应能力。

点击 PhoneUse 原生预览中的文本框后，可以用 Mac 键盘输入英文字母、数字和美式键盘标点。支持回车、Tab、退格和方向键，按住 Shift 配合方向键可以选择文本。输入中文时，请在设备端切换到拼音输入法。⌘ 快捷键仍由 Mac 处理。支持 Android、iOS 模拟器和各版本 iOS / iPadOS 真机。

### 本地 Web 视频预览

应用或守护进程运行后，可用 CLI 启动本地 HTTP 视频预览与控制：

```sh
swift build --product phone-use
.build/debug/phone-use serve 8765
# 指定设备（省略时选择第一台就绪设备）
.build/debug/phone-use --device android:SERIAL serve 8765
```

打开 `http://127.0.0.1:8765/`。`/stream.mjpeg` 是可直接用于 `<img>` 的 MJPEG 流，
`/snapshot.jpg` 返回流的最新画面，`/health` 返回设备、视频来源和输出帧数。
服务只监听本机 IPv4 回环地址，按 Ctrl-C 停止；USB iPhone 首次使用需要允许摄像头权限。

在网页画面上点击、长按或拖动后松开，可执行点击、长按和直线滑动（最长两秒）；按 Esc
或切出网页可取消尚未提交的手势。下方提供 Home、音量和锁屏 / 唤醒，Android 另外提供返回和多任务。
手势在松开后执行，不是实时跟手拖拽，不支持多指触控。设备操作失败会显示原因，不自动重试。
物理 iPhone 的触控使用竖屏坐标；画面方向与设备输入尺寸不一致时会拒绝触控，避免点错位置。

网页通过 `POST /input` 提交操作，使用每次服务启动随机生成的 `X-PhoneUse-Token`，
并校验来源和 JSON 参数；不同网页的操作不会并发执行。服务重启后需要刷新网页。设备尚未输出视频时页面保持等待，`/health` 的 `frames` 为 0，截图返回 503。
单独嵌入下方 `<img>` 只显示视频，不包含控制界面。

MCP 的 `connect_device` 会校验 Web 地址，并仅在连接结果中提示 agent 用自己的内置网页预览打开它。
例如在 T3 Code 中，先检查 `preview_status`，需要新标签页时把返回的 URL 传给 `preview_open`。
需要重新查询地址或使用自定义端口时，可调用 `get_web_preview`（`device?`、`port?`，默认 8765）。
详见 [MCP 页面引导](Documentation/MCP.md#引导模型打开实时控制页)。

```html
<img src="http://127.0.0.1:8765/stream.mjpeg" alt="设备实时画面">
```

画面来自 USB 视频、Android scrcpy、iOS Mirror 或模拟器帧缓冲，不循环调用设备截图接口。
网页优先使用 VideoToolbox 硬件 H.264 编码、WebSocket 传输和 WebCodecs 解码，目标 60 fps，
保留源分辨率（最长边最多 4096 像素，尺寸对齐偶数），不含音频。实际更新率受设备视频源、编码和浏览器性能限制。
浏览器不支持 WebCodecs 或硬件编码不可用时自动回退到 MJPEG（最长边 1920、目标 30 fps）；
`/snapshot.jpg` 保留最长边 4096 的高质量画面。慢客户端只保留有界的在途帧，H.264 丢帧后等待关键帧恢复，避免延迟积累。
页面只显示手机画面和基本按键；点击、长按、滑动直接在画面上操作，↻ 刷新连接。
其他网页嵌入时仍受浏览器混合内容和本地网络访问策略约束。

在侧栏选中设备后，点击屏幕中央的「连接」才会建立预览会话并加载画面。连接过程中可取消，失败后可点击「重试」；切换设备后需要重新点击连接。

### iPhone 与 iPad 远程控制

PhoneUse for iPhone 和 iPad（`Sources/PhoneUseMobile`，Xcode scheme `phone-use-ios`）在 iPhone 或 iPad 上查看并操作这台 Mac 连接的设备。设备工作仍全部在 Mac 上完成，iPhone 和 iPad 只显示画面、发送输入。

1. 在 Mac 的「设置 › iPhone 与 iPad」中开启远程访问，点「配对新的 iPhone 或 iPad…」，Mac 显示 4 位配对码（3 分钟内有效，只能使用一次）。
2. iPhone 与 Mac 在同一局域网，或用 USB 数据线连接 Mac 并打开 App 时，App 会列出这台 Mac；点「配对」并输入配对码。找不到时（例如不在同一网段、通过 VPN 或路由器端口转发），点「输入 IP 地址配对…」，填写 Mac 设置页「连接地址」中的任一 `地址:端口` 和配对码。
3. 配对后选择设备即可全屏查看实时画面，跟手点按和拖动。操作集中在画面上的悬浮球里：轻点打开菜单，使用 Home、锁屏、音量（Android 另有返回和多任务）、旋转、键盘和截图（存入照片）；按住可拖到任意位置，松手后靠向较近的一侧，不挡住要点的内容。键盘弹出时，轻点悬浮球收起键盘。菜单中的「退出全屏」回到顶部标题栏加底部一排按钮的布局（横屏时按钮在右侧），标题栏右侧的全屏按钮可再次全屏；应用会记住上次的选择。点「画中画」或回到主屏幕时，设备画面以画中画浮在其他 App 上方；回到 PhoneUse 即恢复操作。
4. 设备列表右上角的「模拟器」可以搜索并启动 Mac 上已关机或已休眠的 iOS 模拟器，以及已安装但未运行的 Android 模拟器（需要 Android SDK 的 `emulator`），默认就绪后直接打开；列表顶部的「继续操控」会打开上次使用的设备。
5. 多台设备可以同时显示，数量不限：
   - **小窗**：画面左上角的「⌄」（全屏时在悬浮球菜单的「小窗」）把设备缩进 App 内的小窗，回到设备列表继续打开或启动其他设备，新设备会加入小窗。多个小窗层叠成一摞，最上面一台实时播放，后面露出两层边缘，角标显示总数；点角标查看全部小窗并切换、放大或关闭。轻点小窗放大这台设备，其他设备留在小窗中浮在画面上；拖动整摞小窗可贴到左右两侧；把小窗拖出屏幕边缘三分之一以上（会有轻微震动、小窗变淡）再松手，才收成侧边标签，只是朝边缘甩一下不会收起。轻点标签或把它向屏幕内拖出即可恢复，沿边缘上下拖动可调整位置。用 USB 连过 Mac 后，正在使用的这台 iPhone 会在设备列表中标为「此 iPhone」：可以显示它的画面，但不会把触摸和键盘发给它自己，以免点击绕回本机屏幕。
   - **舞台**：把所有设备整合到一个画面，有两种样式。「主次」一台大画面配一排预览（竖屏在下方，横屏和 iPad 在侧边），点预览即与大画面互换；「等尺寸」所有设备排成同样大小的网格，设备多到太小时自动分页。标题栏的布局按钮、悬浮球菜单的「布局」和设备列表的「舞台」都可以切换，App 会记住上次的舞台样式。
   - **添加设备**：画面上的「+」（全屏时在悬浮球菜单）随时可用，可逐台或全部添加已就绪的设备，也可以直接启动 Mac 上的模拟器，就绪后自动加入当前布局。设备列表的「选择」可一次勾选多台在舞台中打开，设备行的长按菜单可「加入小窗」。
6. 悬浮球菜单或底部按钮中的「剪贴板」可以把 iPhone 剪贴板粘贴到设备当前的输入框，或把设备剪贴板复制到 iPhone，借此在两台设备之间传递文字。Android 11 及以上的设备可以点「声音」在 iPhone 上播放设备声音（播放期间设备本身静音）。「录屏」把设备画面录成视频，同时显示多台设备时「同框录制」把所有设备录进同一个视频；开始录制时正在播放的声音会一并录入，停止后存入照片。
7. iPad：Mac 在边栏、设备在右侧，各窗口记住上次打开的 Mac。设备行的长按 / 右键菜单、多选栏和画面「更多」菜单中的「在新窗口中打开」把设备放进单独的窗口，可与其他 App 或其他设备分屏、在台前调度中并排，重新打开 App 后自动恢复。画面默认显示按钮：手机竖长的画面旁放一列带文字的按钮，平板画面下方放一排。接上妙控键盘等硬件键盘后，按键直接发给正在操控的设备（含方向键、Esc，⌘V 粘贴 iPad 剪贴板）；按住 ⌘ 可查看「设备」菜单的快捷键，与 Simulator 一致：⇧⌘H 主屏幕、⌘L 锁定、⌘[ 返回、⌘←/⌘→ 旋转、⌘S 截图、⌘R 录屏、⌘K 键盘、⌘1–⌘9 切换设备、⌘0 进入或退出舞台、⇧⌘0 切换舞台样式、⇧⌘N 添加设备。触控板双指滚动和鼠标滚轮会拖动设备屏幕，右键在 Android 上相当于返回；从其他 App 拖入的文字会粘贴到设备的输入框。

用数据线连接时优先走 USB，不需要同一网络，也不需要本地网络权限；拔掉数据线后正在进行的会话会自动改走局域网或 VPN（如果可达）。iPhone 需要信任这台 Mac。配对后也可通过 Tailscale 等 VPN 连接配对时记录的地址。监听端口默认自动选择并沿用，也可以在同一设置页固定为 1024–65535 之间的端口，便于在防火墙或路由器上放行。改端口后，同一局域网内的 iPhone 会自动找到新端口；只通过 VPN 连接的 iPhone 需要先在局域网连接一次，或用新地址重新配对。远程访问开启期间，关闭最后一个窗口不会退出应用。iPhone 键盘相当于接在设备上的硬件键盘：字母以按键发送，中文由设备自己的输入法组字。协议、配对和视频细节见 [iPhone 远程访问](Documentation/RemoteAccess.md)。

## ADB 依赖下载

首次运行 `scripts/setup-dev.sh` 会从 Google 官方下载固定版本的 macOS Platform-Tools，缓存 ZIP 和解压后的工具位于 `.build/android/`。再次运行会校验并复用缓存。只需单独准备 ADB 时：

```sh
python3.13 scripts/prepare-android-tools.py --download
```

版本、下载地址、ZIP 和解压文件的 SHA-256、上游校验来源及许可证信息记录在 `scripts/android-assets.json`。缓存不完整时会从已校验的 ZIP 重建或重新下载；下载文件校验失败会停止，不使用未验证的文件。只提取运行 ADB 必需的 `adb`、`lib64/libc++.dylib`、原始 `NOTICE.txt` 和 `source.properties`。

离线机器可先从清单中的官方地址获取同一版本 ZIP，再导入（同样校验 SHA-256）：

```sh
python3.13 scripts/prepare-android-tools.py --archive /path/to/platform-tools_r37.0.1-darwin.zip
```

开发运行优先复用 PATH、Android SDK 或 Homebrew 中已有的 ADB，找不到时自动使用 `.build/android/platform-tools/adb`，无需修改 PATH。可以通过 `DEVICEHUB_ADB=/absolute/path/to/adb` 显式指定其他工具。

## iPhone / iPad 无线连接

从侧栏「+」选择「配对附近设备…」，允许 phone-use 访问本地网络，并让设备与 Mac 连接同一 Wi-Fi。
首次不插线配对需要 iOS / iPadOS 27 或更新版本：

1. 在设备的「设置 › 隐私与安全性」中开启「开发者模式」，按提示重启并确认。
2. 打开「设置 › 开发者 › 已配对的 Mac」，选择名称带有 `phone-use` 的这台电脑。
3. 在设备上输入应用配对窗口显示的验证码。若可配对设备直接出现在窗口列表中，也可以点击「配对」，然后在设备上确认。

配对成功后设备会自动加入列表，后续在同一局域网中可被自动发现。关闭配对窗口会停止本次发现、广播及未完成的配对；窗口最多保持三分钟。
系统已信任并通过 Wi-Fi 暴露给 usbmuxd 的设备（包括 Xcode 已连接的设备）会直接出现在列表中，无需重新配对；应用复用系统连接，不导入 Xcode 的配对密钥。
旧版系统或未显示开发者模式时，先通过 USB 连接、信任并完成设置；后台会尝试建立无线配对，之后可拔线重连。USB 与 Wi-Fi 同时可用时优先使用 USB。
设备不再接受这台 Mac 的无线配对时（例如在设备上移除了已信任的电脑），设备会显示「Wi-Fi pairing expired」且不再反复重试。用 USB 连接一次即可自动重新配对，设备上不会出现提示；没有数据线时也可以重新进行附近配对。
设备通过 USB 连接时，检查器中的「Wi-Fi through macOS」开关相当于 Finder 的「在 Wi-Fi 上显示此 iPhone」，开启后应用自身的无线配对失效时仍可通过系统连接使用 Wi-Fi。

### 远程连接（Tailscale）

设备不在这台 Mac 的网络中时，可以通过 [Tailscale](https://tailscale.com) 等组网 VPN 访问：

1. Mac 与设备都安装 Tailscale，并登录同一个 tailnet。
2. 设备先按上文完成一次无线配对（USB 连接一次即可）。
3. 在检查器「Remote access」中填写设备的 Tailscale 名称或地址，例如 `iphone.tailnet-xxxx.ts.net`、
   `100.64.0.5` 或 `[fd7a:115c:a1e0::5]:49152`；CLI 为 `phone-use --device <设备> remote-address <地址>`，
   `--clear` 清除。

守护进程每 10 秒对该地址做一次不触发配对的 TCP 检查，可达时设备以 Wi-Fi 连接出现在列表中，此后连接、截图、
输入和视频与局域网相同。地址可达时优先于局域网地址，因此从 Wi-Fi 进入的会话可以随设备离开当前网络。
只使用应用自身的无线配对；系统 / Xcode 的 Wi-Fi 信任不能远程使用。

iOS 只在设备加入某个 Wi-Fi 时接受新连接（咖啡馆 Wi-Fi、随身 Wi-Fi、另一台手机的热点均可，无需能访问 Mac）；
仅蜂窝网络或设备自己开热点时无法建立新连接，已建立的会话可以继续。设备息屏后 Tailscale 会暂停，
使用期间保持亮屏。经 Tailscale 中继时画面延迟会明显增加。

## iOS 模拟器

本机自建、已启动或有使用记录的 iOS / iPadOS 模拟器会自动出现在设备列表中，连接方式显示为「Simulator」，ID 形如 `simulator:<UDID>`。
在 PhoneUse 的侧栏点「+」，选 iPhone 或 iPad，再选择已安装的系统版本和兼容机型。名称留空会使用机型名。创建后，设备以关机状态加入「Available」，点「启动」即可预览。
右键模拟器行或打开所选设备的「更多」菜单，选择「删除模拟器…」并确认，会永久删除该实例及其数据。Xcode 自动预置且从未启动的模拟器默认隐藏。
需要安装 Xcode，并通过 `xcode-select` 或 `DEVELOPER_DIR` 选中它；无需配对、开发者模式或 USB。
不用的模拟器可以「休眠」：右键模拟器选择「休眠…」，PhoneUse 会关机，只把模拟器中安装的 App（App 本体、沙箱数据容器，以及 App 签名中声明的 App Group 容器）压缩成快照，校验通过后删除整台模拟器，释放系统盘空间。系统设置、钥匙串、照片、系统 App 的数据和 iOS 自动下载的资源都不保存。休眠的模拟器显示在侧栏「休眠」分组，点「恢复」会新建同机型、同系统的模拟器，装回这些 App，关机后把数据放回系统新分配的容器，再开机（UDID 会改变）；再次休眠会更新原快照。快照位置在「设置 → 模拟器快照」中修改，建议放在外置磁盘，修改时会移动已有快照。256 KiB 以上的文件（App 本体、数据库、图片等）按内容放进快照位置下的共享 `Objects` 池，所有快照和每次休眠共用一份，恢复时原样写回并校验；删除快照后不再被引用的文件会自动清理。
可以在 Simulator / Xcode 中启动模拟器，也可以运行 `xcrun simctl boot <UDID>`；关机后设备在列表中显示为未连接。

预览直接显示模拟器的帧缓冲，触控、Home、锁屏和音量键通过 Simulator 的 HID 通道发送，启动应用使用 `simctl launch`。
截图在预览或自动化会话收到画面刷新后直接读取帧缓冲，否则通过 `xcrun simctl io` 截取。返回、多任务键仅适用于 Android。

在 PhoneUse 的「设备设置 → 模拟器工具」中，可以将状态栏设为 9:41、满格信号和 100% 电量，截完图后点「恢复默认」清除该模拟器的所有状态栏覆盖。也可以打开应用深链，或输入已安装应用的 Bundle ID 和 APNs JSON 来模拟推送。推送载荷需要包含 `aps` 对象，UTF-8 大小最多 4096 字节。

```sh
phone-use list-simulator-options
phone-use create-simulator <runtime-id> <device-type-id> [name]
phone-use delete-simulator simulator:<UDID>
phone-use hibernate-simulator simulator:<UDID> [快照名]
phone-use resume-simulator snapshot:<ID>
phone-use delete-simulator-snapshot snapshot:<ID>

xcrun simctl boot "iPhone 17 Pro"
target="iPhone 17 Pro"  # 同名时使用 phone-use list 返回的完整 simulator: 标识
phone-use --device "$target" simulator-status-bar screenshot
phone-use --device "$target" screenshot .build/simulator.png
phone-use --device "$target" simulator-status-bar clear
phone-use --device "$target" simulator-open-url 'myapp://orders/42'
phone-use --device "$target" simulator-push com.example.shop notification.apns
```

## 构建应用

```sh
scripts/build-app.sh             # dist/PhoneUse.app
```

`dist/PhoneUse.app` 包含 Python 运行时、CLI、MCP 服务和独立 ADB；使用者无需安装 Android Studio 或自行下载 ADB。Xcode 工程由 `project.yml` 生成，名称为 `phone-use.xcodeproj`，scheme 为 `phone-use`；iPhone 远程前端的 scheme 为 `phone-use-ios`，真机安装需要在 Xcode 中为该 target 选择开发团队。

打包前先完成上述依赖准备。Release 构建会在编译前检查 Android 资源，打包阶段只校验、复制已准备的固定版本并签名，不自动联网下载 Android 资源。ADB、所需动态库及上游许可证位于 `Contents/Resources/android/platform-tools/`。如需打包自定义版本，可显式设置 `DEVICEHUB_ADB`；此时使用指定工具及其相邻的 `lib64/`、`NOTICE.txt`、`source.properties`，不应用固定版本校验。

| 入口 | SwiftPM 产品 | 应用包内位置 |
| --- | --- | --- |
| 原生应用 | `phone-use-app` | `Contents/MacOS/phone-use` |
| 命令行 | `phone-use` | `Contents/Helpers/phone-use` |
| MCP 服务 | `phone-use-mcp` | `Contents/Helpers/phone-use-mcp` |

### 连接 AI 助手（MCP）

MCP 使用标准输入输出传输，启动命令为应用包中 MCP 服务的绝对路径，无需先启动应用。打开「设置 › AI 助手」（⌘, 或 PhoneUse 菜单 ›「连接 AI 助手…」），页面会按本机安装情况显示导入选项。

- **WorkBuddy、CodeBuddy IDE**：点击对应的添加按钮，将 `phone-use` 合并到用户配置 `~/.workbuddy/mcp.json` 或 `~/.codebuddy/mcp.json`。
- **Cursor**：点击「添加到 Cursor」，然后在 Cursor 中确认安装。
- **Claude Code、Codex、CodeBuddy Code**：检测到对应的 `claude`、`codex` 或 `codebuddy` 命令后，可一键添加或更新。

页面也提供 MCP 服务的实际路径和手动配置 JSON。手动配置时，以安装在 `/Applications` 为例：

```sh
# Claude Code（对所有项目生效）
claude mcp add -s user phone-use -- /Applications/PhoneUse.app/Contents/Helpers/phone-use-mcp

# Codex（写入 ~/.codex/config.toml）
codex mcp add phone-use -- /Applications/PhoneUse.app/Contents/Helpers/phone-use-mcp
```

Claude Desktop、Cursor 等使用 JSON 配置的客户端，在 MCP 配置中加入：

```json
{
  "mcpServers": {
    "phone-use": { "command": "/Applications/PhoneUse.app/Contents/Helpers/phone-use-mcp" }
  }
}
```

已有配置如引用 `DeviceHub.app` 或 `devicehub-mcp`，需要更新为上述路径。对于 Claude Code 和 Codex，设置页会将旧路径显示为「指向其他位置」，点击「更新」即可。设备未就绪时，工具错误会提示助手请用户在 PhoneUse 中完成配对等准备。

默认目录提供 5 个常用设备工具和 `search_tools`、`run_tool`。需要调试网页、操作应用或管理模拟器时，先检索操作，再按返回的参数调用。已有客户端需要完整目录时可传入 `--all-tools`。

`initialize`、`tools/list` 和工具检索由 `phone-use-mcp` 本地应答。原生工具调用通过 `~/Library/Application Support/DeviceHub/mcp.sock`（可用 `DEVICEHUB_MCP_SOCKET` 覆盖）转交应用，在应用进程内执行，与预览共用守护进程和设备会话。首次调用工具时若应用未运行，会以 `--background` 在后台启动应用，不显示窗口、不抢占焦点；点击 Dock 图标或「窗口」菜单可打开主窗口。没有窗口且没有 MCP 客户端连接时，应用在约一分钟后自动退出；有客户端连接时关闭主窗口不会退出应用。应用退出时尚未返回的调用会以工具错误结束，下一次调用会重新连接并按需再次启动应用。

`DEVICEHUB_APP` 可指定要启动的 `.app` 或 `phone-use-app` 可执行文件；SwiftPM 构建中默认使用同目录的 `phone-use-app`。命令行 `phone-use` 仍直接连接守护进程，需要应用已在运行。

MCP 也可通过 `list_devices` → `select_device` → `connect_device` 完成界面的选中与连接流程；选择与界面同步，连接成功后请求预览。省略 `device` 时使用当前选择，并发 agent 应显式指定设备。
多个 agent 可以同时使用同一设备。侧栏和设备画面提示当前或最近操作的 agent，手动操作可随时进行。
提示在 agent 断开、进程退出或空闲 5 分钟后自动清除，也可通过 `release_device` 或界面手动清除。

工具定义、模拟器 UI 树与文本输入、手势、坐标单位及旧调用兼容见 [MCP 操作约定](Documentation/MCP.md)。

## 模拟位置：地图选点与 GPX

适用于 iPhone、iPad 和 iOS 模拟器，暂不支持 Android。选中设备后打开「设备设置」，在 Location 下拉框中可选设备提供的预设；点击「地图选点与 GPX…」打开地图。

- **地图选点**：搜索地点，或直接点按地图，再点击「模拟此位置」。也可以手动输入 WGS-84 纬度和经度。点击「恢复真实位置」结束模拟。
- **GPX 回放**：点击「打开 GPX 文件…」，地图会显示轨迹和起终点。依次读取轨迹点（多段轨迹按文件顺序连接），没有轨迹点时读取路线点，再没有时读取航点。速度可选按记录时间（×1、×2、×5、×10，仅限各点都带时间的文件）或固定速度（步行、跑步、骑行、城市驾车、高速）。可开启循环，可拖动进度条跳转，可暂停和继续。
- 回放时把轨迹切成速度相近的分段，交给设备按段匀速移动（模拟器用 `simctl location start`，真机用 Xcode `devicectl device simulate location route`），设备给出的定位会带速度和方向。Strava 等健身应用依赖这两个字段，只有坐标时会把设备当作没在移动。速度低于约 1 km/h 的路段按静止处理；切换分段时设备的位置会重新开始模拟，间隔约 50 毫秒。
- `devicectl` 不支持路线移动，或不认识这台设备时，退回到每秒设置一次坐标：通过守护进程保持打开的 DVT 位置通道更新，此时设备报告的速度和方向为未知。播放到终点后位置停在终点。点击「停止」或「恢复真实位置」会恢复真实位置。在回放期间选择预设或地图选点，会先停止回放。
- Apple 地图在中国大陆使用 GCJ-02 坐标，与 GPS 和 GPX 使用的 WGS-84 相差数百米。PhoneUse 会在地图上选点时自动换算，轨迹也按换算后的坐标绘制，所以写入设备的始终是 WGS-84 坐标。港澳台不换算。边界附近数公里内按近似区域判断，可能判断错误。
- MCP 用 `set_location` 的 `gpx_path` 回放，见 [MCP 操作约定](Documentation/MCP.md#设备设置)。

## iPhone 和 iPad 网络

在 PhoneUse 中选择已就绪的真机，打开工具栏的「网络请求」，用顶部的「实时连接」「整机弱网」切换。两者都无需填写 Bundle ID 或修改 App。

### 实时连接

1. 用 USB 线连接设备，点击「开始抓包」。PhoneUse 通过设备自带的系统抓包服务（与 `rvictl` 相同）读取所有网卡上的数据包，按连接汇总后每秒刷新。
2. 每行显示所属进程，系统进程代 App 联网时同时显示归属 App；另显示目标域名和端口、协议类型（TLS、HTTP、QUIC、DNS、TCP、UDP）、上下行正文字节数和开始时间。用过滤框按 App、域名、IP 或 URL 筛选，右键可复制目标地址。
3. 域名依次取自 TLS 握手的 SNI、明文 HTTP 的 `Host` 和抓包期间看到的 DNS 应答。明文 HTTP 另显示每个请求的方法、完整 URL（含查询参数）和状态码。HTTPS 与 QUIC 的路径、请求头和正文均已加密，不会解密。
4. 点击「停止抓包」结束，已采集的连接仍保留在列表中。切换设备或关闭窗口也会结束抓包。列表保留最近 1000 条连接。

只能通过 USB 抓包：设备不通过 RemoteXPC 提供该服务，Wi-Fi 连接又会把抓包数据流本身再次抓进来。Mac 与设备之间的调试隧道会被过滤。设备开着 VPN 类应用时，同一份流量会出现两次：`utun` 上是原始 App 的连接，`en` 上是 VPN 进程的外层连接。广播、组播等没有归属套接字的包显示为「未知进程」。

### 整机弱网

选择网络档位，点击「启用整机弱网」。档位、上下行带宽、延迟和丢包率来自所选设备的开发服务，实际可用项因系统而异。

点击「恢复正常网络」即可结束。切换面板后条件仍由该设备会话保持，回到面板可查看或结束。设备的调试连接关闭时，iOS 会释放该连接启用的条件。若 Xcode 已在模拟其他条件，PhoneUse 会显示占用状态。

## 模拟器网络请求与限速

1. 在 PhoneUse 选择已启动的 iOS 17 或更高版本模拟器，打开「网络请求」并点击「导出接入文件」。把导出的 Swift 文件加入自己的应用 target。
2. 在应用的网络层用 `PhoneUseNetworkDebug.session()` 创建需要调试的前台会话。已有缓存、Cookie 或超时配置可通过 `session(configuration:)` 传入。用 Debug 配置重新构建并安装应用。
3. 在 PhoneUse 填写应用的 Bundle ID，选择「不限速」或 32、128、512、2048 KiB/s，点击「重启应用并开始」。状态变为「已连接」后操作应用。上下行分别共享所选带宽，同方向的多个连接共享额度。
4. 列表显示最近 300 个完成的任务，包括方法、主机和路径、最终 HTTP 状态、耗时、上传与下载的正文字节数。查询参数、URL 中的用户名和密码、请求头和正文不会进入列表。HTTPS 使用应用原有的证书校验。
5. 点击「结束并重启应用」恢复普通会话。切换设备或关闭窗口也会结束调试。若模拟器在调试期间被关机，下次直接从模拟器启动应用即可。

作用范围是本次启动的目标应用中通过接入文件创建的前台 URLSession。后台会话、已有的 `URLSession.shared`、WKWebView 和自建 socket 不在覆盖范围内。Release 构建以及从 Xcode 或模拟器直接启动时使用普通 URLSession。

## 设备性能

选择已就绪的设备，打开工具栏的「性能」。无需打开屏幕预览。面板可见时约每秒采样一次，趋势线显示最近一分钟，指针移到线上可查看对应时刻的数值。切换页签或设备后停止采样并清空记录。右上角可暂停，或以 JSON 复制最近一次采样。

| 指标 | iPhone / iPad 真机 | Android | iOS 模拟器 |
| --- | --- | --- | --- |
| CPU | 整机与每个核心 | 整机与每个核心 | 模拟器进程占这台 Mac 全部核心的比例 |
| 内存 | 已用与总量（App、联动与压缩内存） | 已用与总量（总量减可用） | 模拟器进程的物理内存合计 |
| 帧率 | 整屏 Core Animation 帧率与 GPU 利用率 | 前台应用的界面渲染帧率与卡顿比例 | — |
| 电池 | 电量、充电状态、温度、电压、功率 | 电量、充电状态、温度、电压 | — |
| 温度 | — | 系统热状态，以及 CPU、GPU、机身和电池温度 | — |
| 进程 | CPU 占用最高的 8 个进程及物理内存 | 同左（常驻内存），另显示前台应用 | 同左 |

- 整机 CPU 以全部核心为 100%。进程 CPU 以单个核心为 100%，多线程负载可能超过 100%。
- 画面静止时帧率为 0。Android 只统计前台应用的界面渲染（`dumpsys gfxinfo`），不包括 SurfaceView、游戏引擎等直接绘制到 Surface 的画面。
- iOS 真机通过开发者服务的 Instruments 采样，首次约需 2 秒，之后立即返回。停止查询 20 秒后关闭采样通道。采样服务 `sysmond`、`DTServiceHub` 本身会出现在进程列表中。
- Android 每次通过一条 `adb shell` 命令采样，约需 1 秒。

MCP 用 `get_performance` 读取同一份数据，见 [MCP 工具](Documentation/MCP.md)。

## 安装应用

在 PhoneUse 中选中已就绪的设备，打开工具栏「更多（…）→ 安装应用」，选择「从本地文件安装…」或「从网络链接安装…」。网络链接支持 HTTP 和 HTTPS，由 Mac 下载，可使用局域网地址或带签名参数的直链。安装无需先打开投屏。

| 目标 | 安装包 |
| --- | --- |
| iPhone / iPad 真机 | 该设备有权安装的已签名 `.ipa` |
| 已启动的 iOS 模拟器 | 为 iOS Simulator 编译的 `.app`，网络安装请将一个模拟器版 `.app` 放在 ZIP 顶层再提供下载链接。 |
| Android 真机或模拟器 | 一个可独立安装的 `.apk`，同签名兼容版本支持覆盖更新 |

CLI 可先运行 `phone-use list` 查找设备，再执行 `phone-use --device <设备标识> install "/path/to/package"` 或 `phone-use --device <设备标识> install "https://example.com/build.apk"`。MCP 的 `install_app` 接受 `path`（Mac 上的绝对路径）或 `url`（下载链接），二选一。

## 应用沙箱文件

选择就绪的 iPhone、iPad、Android 真机或 Android 模拟器，打开工具栏「…」菜单中的「应用沙箱…」，搜索并选择应用，再点击「在 Finder 中打开」。
iOS 列表按需加载应用图标；Android 列表显示当前用户安装的包名和访问状态。
沙箱会挂载成 Finder 原生的只读卷，可使用列表/分栏浏览、快速查看、拖拽复制到 Mac。
重复打开同一应用会复用挂载；在 Finder 或应用选择弹窗中「弹出」即可断开。
关闭选择弹窗不会卸载卷；设备连接结束或守护进程退出时会清理挂载。

iOS 使用 House Arrest/AFC，Android 使用经授权的 ADB 和系统 `run-as`。两者都通过本机回环地址的 WebDAV 提供只读卷，
每个卷使用随机访问地址，仅允许读取，不需要安装 Samba 或额外的文件系统驱动。
目录和文件内容可能被 Finder 缓存，设备端文件变化后可弹出并重新挂载刷新。
iOS 应用列表通过 Xcode/CoreDevice 获取，需本机提供 `devicectl` 且能识别目标设备。
应用是否开放容器以实际请求结果为准，开发签名或 Debug 名称本身并不保证权限。
Android 仅能读取系统允许 `run-as` 的可调试应用，可浏览 `files`、`databases` 等应用目录。Finder 挂载暂不支持 iOS 模拟器；任意系统路径、Keychain、iCloud Drive 和第三方文件提供器
不在此功能范围内。

MCP 通过 CoreDevice 或 ADB 读取文件，不依赖 Finder 挂载，沿用设备选择规则，也可显式传入 `device`：

- `list_apps`：可选 `search`，返回应用及容器访问权限。
- `list_sandbox_files`：必填 `bundle_id`，`path` 默认为 `.`；返回文件类型、大小、修改时间，
  支持 `offset` / `limit` 分页（默认 200，最多 500），存在后续条目时返回 `next_offset`。
- `read_sandbox_file`：传入 `bundle_id` 和容器相对 `path`，返回最多 64 KiB 的 UTF-8 文本。
- `download_sandbox_file`：另传 `destination`（运行 PhoneUse 的 Mac 上的绝对文件路径），
  下载成功后返回 `local_path`。不递归下载目录，不跟随所选符号链接。

例如先列出应用，再用返回的 Bundle ID 浏览 iOS 的 `Library`，或用 Android 包名浏览 `files`。所有远端路径都相对应用数据容器，
不接受绝对路径或 `..`。运行中的 SQLite 数据库可能依赖 WAL/SHM；单独下载 `.db` 文件不代表
取得了一份一致的数据库备份。

## 自动更新与发布

正式应用通过 Sparkle 检查并安装更新；安装包、更新 ZIP 和签名清单随本仓库的 [GitHub Release](https://github.com/andy-sheng/phone-use/releases) 一起发布。推送 `vMAJOR.MINOR.PATCH` 标签可触发 Actions 完成测试、签名、公证和发布。首次配置、密钥管理与验证步骤见 [自动更新与发布](Documentation/AutomaticUpdates.md)。

## 改名兼容

项目由 DeviceHub 改名为 phone-use，应用名为 PhoneUse，应用标识为 `cn.andysheng.phoneuse`（原 `dev.devicehub.app`，改标识后需重新授予摄像头等系统权限）。为延续现有设备记录，`~/Library/Application Support/DeviceHub`、日志目录和 `DEVICEHUB_*` 环境变量保持兼容。Swift framework 改名为 `PhoneUseKit`；Python 模块沿用原名。

## 连接故障与诊断日志

PhoneUse 默认保存诊断日志。发生连接、截图或任务超时后，在出现问题的应用中选择 **帮助 → 导出诊断日志…**，保存 ZIP，并说明发生时间、USB / Wi-Fi 连接方式及操作步骤。无需连接开发机，也无需提前开启调试模式。只有安装包含此功能的版本之后发生的问题才会有这些记录。

- PhoneUse：`~/Library/Logs/DeviceHub/`。
- 「帮助 → 打开诊断日志文件夹」可直接查看原始文件；`DEVICEHUB_HOME` / `DEVICEHUB_LOG_DIR` 自定义身份仍生效。

结构化 JSONL 记录应用版本、macOS 版本、UTC 时间、进程与会话 ID，以及设备连接类型、设备系统版本、截图起止、服务重连、底层超时、预览错误和守护进程输出。设备 ID 在新增的结构化字段中用摘要表示。请求不记录参数或图像内容；日志不写入 CLI、MCP 或桥接协议的 stdout。守护进程和 worker 的 stderr 由应用持续收集，关闭应用后仍可查看。

每个 Swift 进程日志文件上限约 2 MiB，保留一个轮转文件；同一应用目录最多保留 40 个该类日志文件（约 80 MiB，创建/轮转时清理）。导出至多包含这 40 个文件；每个文件只取末尾 2 MiB，截断情况和读取失败会写入 `manifest.json`。磁盘不可写时诊断功能降级，不阻止设备操作。

诊断包不收集截图、配对凭据、插件资源、任务文件或环境变量。原有守护进程及插件的文本消息仍可能包含设备名称、网络地址、路径及用户内容，分享前可解压检查。导出不会自动发送任何数据。

插件与任务功能已移至 Automation 应用（`cn.andysheng.automation`）。它继续读取原有的插件目录 `~/Library/Application Support/DeviceHub/Plugins` 和任务库，插件格式不变；守护进程状态放在 `~/Library/Application Support/cn.andysheng.automation`。

详见[Automation 仓库](https://github.com/andy-sheng/Automation)和[平台隔离与视频流](Documentation/DevicePlatforms.md)。
