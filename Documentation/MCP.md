# PhoneUse MCP 操作约定

PhoneUse 的工具命名和操作参数以 **sim-use 0.16.0** 为主要参照，并参考
XcodeBuildMCP（现已改名为 MobileBuildMCP）的 UI 自动化定义。工具在应用进程内通过
PhoneUseKit 的共享设备会话执行；无需另装 sim-use、idb、XcodeBuildMCP 或测试 runner。

## 按需发现工具

默认 `tools/list` 提供 8 个入口：`list_devices`、`select_device`、`connect_device`、`release_device`、`describe_ui`、`screenshot`、`search_tools` 和 `run_tool`。后文使用具体操作名。对尚未列出的操作，可以分步查找并执行：

1. 调用 `search_tools`，传入 `{"group":"chrome","query":"console"}` 查看控制台相关操作。省略参数会得到各组的操作数。多项匹配每次最多返回 8 条名称和说明，用 `next_offset` 翻页。
2. 传入 `{"query":"chrome_list_console_messages"}` 查看该操作的完整参数和注解。
3. 向 `run_tool` 传入 `{"name":"chrome_list_console_messages","arguments":{"pageId":1}}`。这里的 1 是示例，实际编号取自 `chrome_list_pages`。返回值与直接调用相同。

需要按工具名配置客户端权限或直接列出完整工具集时，在 `phone-use-mcp` 后面加 `--all-tools`。默认模式下客户端会将经 `run_tool` 发起的操作视为同一个可能修改设备或文件的工具。

## 发现、观察、操作、验证

1. 调用 `list_devices`，查看设备状态及 `capabilities`。`state: ready` 表示可连接。另看 `lock_state` 判断屏幕是否锁定。自建或此前用过的关机模拟器，以及本机已安装但未运行的 Android 模拟器（`avd:<名称>`）也会列出，可用 `start_simulator` 启动。
2. 调用 `select_device` 选择设备，再调用 `connect_device` 建立连接并请求预览，对应界面的选中与连接。
   `select_device` 不连接设备，也可选择尚需配对等准备的设备；`connect_device` 只连接 `ready` 设备。
   省略 `device` 时使用 PhoneUse 当前选中设备；没有选中设备时，只能自动选取唯一的就绪设备。
   当前选择与界面、所有 MCP 客户端共享，并发 agent 应显式传入完整标识。名称匹配不唯一会报错。
   当前选中设备不可用时不会静默换到另一台设备。
   连接成功后会重新查询 `lock_state`。若为 `locked`，先按 `unlock_hint` 解锁，再启动应用或发送输入。若为 `unknown`，先观察当前界面。黑屏本身无法确认锁屏状态。
3. Android、iOS 模拟器和真机中的开发签名应用优先用 `describe_ui` 读取界面，并用 `id`、`label` 或 `label_contains` 定位。
   Android 读取当前窗口，选择器点击匹配控件可见区域的中心。iOS 真机中的系统/App Store/TestFlight 应用或未暴露无障碍节点的自绘控件使用 `screenshot`，根据返回图像的坐标操作。
4. 操作后再次读取 UI 树或截图验证。返回 `input_sent: true` 仅表示输入已发送，
   `ui_change_verified` 仍为 `false`，不表示页面或字段已经按预期变化。

### Agent 活动提示

多个 agent 可以同时使用同一台设备，手动操作也可以随时进行。侧栏和设备画面显示正在执行调用的 agent；多个调用重叠时，优先显示其中最近开始的一个。全部调用结束后，提示显示最后完成操作的 agent，空闲 5 分钟后自动隐藏。

`list_devices` 的 `occupied_by` 给出提示中的 agent 名称和工作目录，`occupied_by_you` 表示是否为当前调用方。名称来自 MCP 客户端初始化时的 `clientInfo`。查询列表不会改变提示。

`release_device` 可清除调用方的活动记录。连接关闭或相关进程退出时也会清除。用户可在设备画面或侧栏右键菜单中清除使用提示，正在进行的操作会继续。

### 引导模型打开实时控制页

读取 `connect_device` 的结果后再安排后续设备操作。连接成功后，工具会检查 Web 服务的身份、设备标识和首帧。
验证成功时，结果直接提供 URL、打开指引和下一步参数。每次连接只提供一次指引。截图、UI 树、启动应用和输入工具只返回各自的操作结果。

`connect_device` 的 `structuredContent` 包含以下字段：

| 字段 | 含义 |
| --- | --- |
| `lock_state` | 本次读取的屏幕状态，取值为 `locked`、`unlocked` 或 `unknown` |
| `passcode_required`、`unlocked_since_boot` | iOS 真机有系统回读时提供。仅凭当前无需密码，仍可能无法确定屏幕是否锁定 |
| `unlock_hint` | 已确认锁屏时提供。若重启后尚未首次解锁，提示用户手动解锁 |
| `web_preview.available`、`web_preview.url` | 服务是否验证成功；只有成功时才附 URL |
| `web_preview_pending` | 当前未取得已验证的 URL |
| `next_required_action` | 有已验证的地址时为 `open_url` |
| `next_action_target`、`next_action_arguments` | `client_browser` 和 `{ "url": "…" }`，供 agent 的内置网页预览使用 |
| `web_preview.browser_opened_by_tool` | 始终为 `false`，页面由 agent 打开 |

`open_url` 指使用 **agent 自带的网页预览工具** 打开 `web_preview.url`。在 T3 Code 中，先用
`preview_status` 查看标签页。需要新开标签页时，用 `preview_open` 传入连接结果中的 URL、
`open: true` 和 `reuseExistingTab: false`。同一 URL 已打开时可复用现有标签页。
预览工具需能访问 PhoneUse 所在 Mac 的回环地址。若当前工具无法访问，或用户及宿主限制打开页面，
可分享已验证的链接并继续使用设备工具。

Web 服务由 CLI 启动，例如 `phone-use --device <UDID> serve 8765`。检查失败时，`connect_device`
保留连接成功结果，在 `web_preview.error` 提供原因，截图及输入仍可继续。启动服务后，可用
`get_web_preview` 重新验证并取得地址。该工具只查询状态和 URL，自定义端口会用于同一设备后续的连接检查。
更新后需重新启动 PhoneUse 宿主并重连 MCP 客户端，以加载新工具和初始化说明。

```json
{"name": "get_web_preview", "arguments": {"device": "<UDID>", "port": 8765}}
```

## 调用记录

PhoneUse 右侧“调用记录”页签实时显示 agent 发起的 MCP 工具调用，包括工具名、请求中的设备、
开始时间、执行中/已完成/失败状态、耗时及结果摘要。展开一条记录可查看参数和文本结果或错误。
记录覆盖所有设备，最新调用置顶；不传 `device` 时显示“自动选择设备”。
应用后台启动时也会记录，打开窗口后可查看；仅在内存中保留最近 200 条，退出即清空。
“清空记录”不取消正在执行的调用。参数和文本结果有长度上限，截图只显示类型，不保留图片编码。
这里记录的是 MCP `tools/call`，不包括侧栏自动刷新的 UI 树或手动操作；“已完成”表示工具返回成功，
不代表设备界面变化已经验证。

小窗（仅显示屏幕）模式下，点击标题栏的侧边栏按钮或按 ⌥⌘0，可在设备旁打开半透明的调用记录面板。
每条调用占一行，显示状态、工具名、耗时和单行参数摘要；点击展开参数与结果，右键可拷贝。
面板在设备右侧展开，靠近屏幕右边缘时改在左侧，设备位置保持不变；点面板右上角的关闭按钮、
再次点击侧边栏按钮或按 ⌥⌘0 即可关闭。面板开关状态会被记住，下次进入小窗时恢复。

## 录屏

调用 `start_recording` 后可以继续使用其他工具，完成操作后将返回的 `recording_id` 传给 `stop_recording`。每台设备同时支持一段 MCP 录屏，切换选中设备不会改变这段录屏的目标。录屏可在后台进行，文件保存在运行 PhoneUse 的 Mac 上，默认目录为 `~/Library/Application Support/PhoneUse/Recordings/`。

iOS 模拟器录制开始时的活动屏幕。iOS 真机按连接能力使用原生录屏、USB 视频或 Mirror 视频。Android 真机和模拟器录制共享画面流中的 H.264 视频，不另开视频连接，与 App 中的预览可同时进行；旋转、重连等让画面流重启时录屏结束并保留已录部分。仅有截图的连接不支持录屏。

## 工具

PhoneUse 窗口右侧的“界面结构”页签会实时显示同一份 `describe_ui` 文本。
先连接所选设备。面板打开时，每次读取完成后，iOS 模拟器间隔 1 秒刷新，iOS 真机和 Android 设备间隔 3 秒刷新，错误后至少等待 5 秒。支持暂停、立即刷新和复制。
切换页签、隐藏面板或进入紧凑窗口后停止读取；切换设备时清空旧内容，并忽略旧请求的迟到结果。
读取失败会显示错误及上次成功更新时间，后续刷新继续尝试。它复用预览会话，单纯选中设备不会建立连接。

| 工具 | 主要参数 | 支持范围与含义 |
| --- | --- | --- |
| `list_devices` | 无 | 列出 iOS / Android 真机以及运行中或此前启动过的 iOS 模拟器，返回设备状态和能力 |
| `select_device` | `device` | 切换 PhoneUse 界面选中设备，不建立连接 |
| `connect_device` | `device?` | 连接设备、请求原生界面预览，并自动校验 Web 地址，返回浏览器下一步 |
| `release_device` | `device?` | 清除调用方的活动记录；没有自己的记录时返回 `released: false` |
| `unlock_device` | `device?` | 使用 PhoneUse 为该设备保存的数字密码解锁，返回 `status` 和 `unlock_verified` |
| `get_web_preview` | `device?`, `port?: 8765` | 检查已运行的本地 Web 服务，返回匹配设备的控制页地址 |
| `list_web_pages` | `device?` | 枚举 iPhone / iPad 真机上可检查的 Safari 标签页和 App WebView，返回标题、URL 和 `page_id` |
| `attach_web_page` | `page_id`, `device?` | 附加到页面并开始接收控制台事件，返回 `session_id` |
| `read_web_console` | `session_id`, `after?: 0`, `device?` | 每次读取最多 32 条事件，下次传回 `next_cursor` |
| `evaluate_web_javascript` | `session_id`, `expression`, `device?` | 在页面中执行 JavaScript，返回类型及可序列化的值 |
| `detach_web_page` | `session_id`, `device?` | 释放页面及日志缓存 |
| `describe_web_protocol` | `device?`, `domain?` | 列出 WebKit 域，或查看某个域的命令、参数、返回字段和事件 |
| `send_web_command` | `session_id`, `method`, `params?`, `target?`, `device?` | 发送原生 WebKit 命令，返回 `result` 或大结果的 `data_id` |
| `read_web_events` | `session_id`, `after?: 0`, `domain?`, `device?` | 按独立游标读取全部协议事件，支持按域筛选 |
| `read_web_data` | `session_id`, `data_id`, `offset?: 0`, `device?` | 读取大结果或事件的下一段 JSON 文本 |
| `get_web_dom` / `get_web_css_styles` | `session_id`, `device?`；样式另需 `node_id` | 获取文档节点或元素的计算样式 |
| `start_web_network` / `get_web_response_body` | `session_id`, `device?`；响应体另需 `request_id` | 开始网络采集，或获取一个已完成请求的响应体 |
| `reload_web_page` | `session_id`, `device?` | 重新加载已附加的页面 |
| `start_recording` | `device?` | 开始录制 MP4，返回 `recording_id`、设备标识和 Mac 上的 `local_path` |
| `stop_recording` | `recording_id` | 按开始时返回的 ID 停止录制，等待文件写完后返回 `local_path` |
| `screenshot` | `device?` | JPEG 图像、尺寸、平台、坐标单位与原点 |
| `get_performance` | `device?` | 一次性能采样：整机 CPU（含每核）、内存、帧率、电池、Android 热状态与前台应用，以及 CPU 占用最高的进程；iOS 真机另含 GPU 利用率。模拟器只统计其在 Mac 上的进程。平台未提供的字段省略，不打开屏幕预览 |
| `list_crash_reports` | `device?`, `process?`, `kind?`, `limit?: 20` | 列出设备保留的崩溃、卡死（ANR）、内存终止（Jetsam）、资源超限和 panic 报告，新的在前，返回 `report_id` |
| `read_crash_report` | `report_id`, `device?` | 以文本读取一份报告：异常、终止原因和崩溃线程的调用栈，最多 48 KiB |
| `download_crash_report` | `report_id`, `destination`, `device?` | 将完整的原始报告保存到 Mac 上尚不存在的绝对路径，供符号化或分享 |
| `start_device_logs` | `process?`, `level?`, `device?` | 开始缓存设备系统日志，返回 `log_id`；不包含此前的日志 |
| `read_device_logs` | `log_id`, `after?: 0`, `contains?`, `level?`, `limit?: 100`, `device?` | 从游标处读取日志，下次传回 `next_cursor` |
| `stop_device_logs` | `log_id`, `device?` | 停止并清空这份日志缓存 |
| `describe_ui` | `device?`, `format?: outline/json` | 读取 Android 当前窗口、iOS 模拟器或 iOS 真机开发签名应用的 UI 树，默认返回简洁文本 |
| `inspect_accessibility` | `device?`, `direction?: forward/backward`, `limit?: 1–50`, `include_value?`, `include_spoken?` | iOS 真机按无障碍焦点顺序批量检查元素，可选读取非安全字段的值和朗读文本，可能滚动页面 |
| `audit_accessibility` | `device?`, `checks?: string[]`, `annotate_screenshot?` | iOS 真机运行当前页面的原生无障碍审计，返回问题详情、修复建议、解析后的区域、对比度及可选截图标注 |
| `navigate_accessibility` | `action`, `x?/y?`, `element_action?`, `highlight?`, `return_screen?` | iOS 真机持续无障碍检查会话：支持 `first/last/next/previous/current/stop`、按坐标定点检查（`point`）、执行控件 Action（`perform_action`）与屏幕高亮截图 |
| `voiceover_accessibility` | `action`, `wait_seconds?`, `return_screen?` | iOS 真机与模拟器的 VoiceOver 状态/开关、真实手势操作（`next/previous/activate/increment/decrement`）与朗读/通知验证（`observe`） |
| `run_accessibility_regression` | `scenarios?`, `run_audit?`, `checks?`, `capture_screenshots?`, `annotate_screenshots?`, `save_directory?`, `restore_settings?` | iOS 与 Android 自动无障碍设置回归：依次应用动态字体、深色模式、增强对比度等预设，截图、审计并对比基线差异，结束后自动恢复原始设置 |
| `tap` | `x, y` 或一个元素选择器；`duration?` | 坐标点击支持可选按住时长；元素点击在 iOS 使用实时无障碍激活，在 Android 点击匹配控件可见区域的中心 |
| `long_press` | `x, y, duration?` | 长按，默认 **0.8 秒** |
| `touch_path` | `points` 或 `fingers`，`duration?, return_screen?` | 单指（`points`）或多指（`fingers`，每指一条轨迹）沿多个坐标连续拖动，全程一次按下和抬起；默认 **0.5 秒** |
| `swipe` | `start_x, start_y, end_x, end_y, duration?` | 单指拖动，默认 **0.3 秒** |
| `gesture` | `preset, duration?`；双指缩放另有 `scale?, center_x?, center_y?, radius?` | 四个滚动、四个边缘手势和双指缩放；边缘默认 **0.3 秒**，其余默认 **0.5 秒** |
| `button` | `button` 或 `buttons`，`duration?` | 硬件按钮或组合键，可指定按住时长 |
| `install_app` | `path` 或 `url` | 选择 Mac 上的绝对路径或 HTTP(S) 直链。iOS 真机使用签名 IPA，Android 使用单个 APK。iOS 模拟器使用本地 .app 或顶层包含一个模拟器版 .app 的网络 ZIP。成功后返回目标设备标识、包文件名和 `installed: true`。 |
| `launch_app` | `bundle_id` | iOS bundle ID 或 Android 包名/activity，启动或重新启动已安装的应用；正在运行的应用会先结束再启动（Android 使用 `am force-stop`） |
| `type_text` | `text`，可选元素选择器 | 所有设备支持 Unicode。Android 和 iOS 真机经设备剪贴板整段粘贴，模拟器的 US 键盘文本逐键输入；指定选择器时先激活文本框（Android 先点击该控件） |
| `read_clipboard` | 无 | 只读取设备剪贴板中的文字和图片，不改动剪贴板，也不发送输入 |
| `write_clipboard` | `text`、`images` 至少一项 | 用文字和 Mac 上的图片文件替换设备剪贴板，不粘贴，也不发送输入 |

`connect_device` 等待设备会话打开后返回 `session_connected: true` 和 `preview_requested: true`；
这不代表已收到视频首帧（`first_frame_verified: false`）。窗口可见时启动预览，后台无窗口时保留请求，
打开窗口后开始预览；不会主动弹出窗口。已有会话会被复用。连接期间若用户切换选择，旧请求不会切回设备，
并报告选择已改变。配对、信任和开发者模式仍由设备与应用设置完成。
旧的直接调用方式仍可用：`screenshot`、`tap` 等会按需建立共享会话，无须强制先执行这两个新工具。

在 PhoneUse 设备列表中右击目标设备，选择「设置解锁密码…」，选择「无密码」，或输入设备已有的 4 位、6 位数字密码，再点「保存」。这只设置本机 PhoneUse 的解锁方式。iOS 模拟器默认先尝试无密码解锁。「设备设置 → 设备解锁」显示当前密码状态，点击「设置密码…」或「更改密码…」即可打开同一弹窗。已保存密码的设备在列表中显示钥匙图标。设备设置与预览工具栏中的「解锁」和
`unlock_device` 共用这项配置。MCP 调用只接受设备标识。无密码的普通锁屏可以直接尝试解锁。
iPhone 的 USB 镜像可能只显示密码页背景。iOS 解锁会先读取本机钥匙串，再用原生截图观察锁屏：黑屏时先唤醒，
然后每次只发送一个打开密码页的操作（面容 ID iPhone 先上滑，其他设备先按主屏幕键）。每次打开都会先尝试面容 ID，
数字键可能闪现、隐藏，三到五秒后再出现；期间不再发送任何输入。只有相邻两张截图的空密码框和十个数字键位置一致时，
PhoneUse 才按这张图上的坐标连续输入整个 PIN，最后回读系统锁屏状态。键盘始终无法确认或输入框已有内容时返回 `needs_user_unlock`。
iOS 密码键盘识别支持简体中文、繁体中文和英文。真机重启后首次解锁需要用户操作。Android 需要已授权 ADB，
PhoneUse 在读取钥匙串后，从系统界面快照确认空密码框和十个数字键的位置；密码页尚未出现或屏幕已熄灭时会重新唤醒并再读几次。之后连续点按，再回读锁屏状态。点按期间会检查系统密码页是否仍可见。无法快速读取密码页状态的机型会重新核对布局，需要按回车的设备会再确认密码框已有输入。
钥匙串只允许保存密码时的 PhoneUse 签名读取该密码。重新构建了临时签名的开发版后，请在「钥匙串访问」中删除「PhoneUse 设备解锁」条目再重新保存，或用固定证书签名构建。

`unlocked` 和 `already_unlocked` 表示回读成功。`no_passcode_required` 表示真机当前无需密码，
但系统没有提供锁屏界面状态。`needs_saved_pin` 要求用户在 GUI 保存密码，`needs_user_unlock` 要求用户在设备上解锁。
`unlock_unconfirmed` 表示密码可能已经发出，但设备未确认解锁。在「设备设置 → 设备解锁」中再次点击「解锁」，或再次点击预览工具栏的解锁按钮，即可用已保存的密码再试一次。MCP 会暂停再次输入该密码，等待用户手动重试或更新密码。iOS 在首次点按前遇到截图或锁屏状态读取错误时可直接重试。

输入操作（不含选择、连接与解锁）共同支持 `device`、`pre_delay`、`post_delay` 和 `return_screen`。
新参数 `duration`、`pre_delay`、`post_delay` 均以**秒**为单位；时长须大于 0 且不超过
10 秒，延迟允许 0–10 秒。`return_screen: true` 在操作及 `post_delay` 后再等待 0.6 秒截图。
截图失败会明确报告“操作已发送、截图失败”，不会将它伪装成输入失败或自动重发输入。

### 设备管理、旋转、折叠与屏幕尺寸

先调用 `list_management_actions` 查询所选设备在当前状态下可用的管理操作。休眠的模拟器在 `list_devices` 中以 `connection: snapshot` 列出，并附带 `apps`、`snapshot_bytes`、`hibernated_at`；由快照恢复的模拟器行带 `resumed_from`。Agent 用完自己恢复的模拟器后应调用 `hibernate_simulator` 释放空间；其他模拟器只在用户要求时休眠。每次执行时会重新检查设备与本机工具链。关机模拟器可从 `list_devices` 取标识后直接传给 `start_simulator`；它会等待启动完成，设备发现列表可能稍后刷新。Android 模拟器的标识随状态改变：关机时为 `avd:<名称>`，开机后为 `android:emulator-<端口>`；两种状态下 `avd` 字段相同，运行时也可以用 `avd:<名称>` 指定它。

| 工具 | 参数与效果 |
| --- | --- |
| `list_simulator_options` | 列出本机已安装的 iOS 运行时和各版本兼容的 iPhone / iPad 机型，以及已安装的 Android 系统镜像（`system-images;…`）和机型，无需选择设备。某个平台不可用时，`unavailable` 说明原因 |
| `create_simulator` | 传入同一组选项中的运行时标识 `runtime` 与机型标识 `device_type`，可选 `name`。返回新设备的 `simulator:<UDID>` 或 `avd:<名称>`，保持关机，等待设备发现刷新后即可管理 |
| `start_simulator`、`shutdown_simulator` | 启动或关闭指定的 iOS 或 Android 模拟器，返回之后应使用的设备标识。对休眠的模拟器（`connection: snapshot`），`start_simulator` 会从快照新建模拟器、恢复应用和数据并启动，返回新的 `simulator:<UDID>` 和 `resumed_from` |
| `hibernate_simulator` | 关机后把模拟器中安装的 App 及其沙箱和 App Group 数据压缩为快照（系统设置、钥匙串、照片等不保存），校验通过再删除模拟器以释放磁盘；须显式传完整设备标识 `device`，可选 `name` 作为快照名。从快照恢复的模拟器会更新原快照。返回 `snapshot`、`snapshot_bytes`（单独存放时的大小）、`snapshot_shared_bytes`、`stored_bytes`（本次实际新增，大文件与其他快照共享）、`freed_bytes` |
| `delete_simulator_snapshot` | 永久删除休眠模拟器的快照；须显式传 `snapshot:` 标识 |
| `restart_device`、`rename_device` | 对模拟器或支持该能力的 iPhone / iPad 重启、改名，重启也适用于 Android 真机；改名传 `name`，设备标识不变 |
| `erase_simulator`、`delete_simulator` | 分别抹掉应用、数据与设置，或删除整台 iOS 或 Android 模拟器；运行中的 Android 模拟器会先关机，抹掉后保持关机；均须显式传完整设备标识 `device` |
| `unpair_device` | 解除与 Xcode 的配对；须显式传完整真机标识 `device` |
| `show_device_in_finder`、`open_carplay_simulator` | 前者在 Mac 打开设备目录并返回路径；后者为有线 iPhone 打开已安装的 CarPlay Simulator |
| `collect_sysdiagnose` | 从支持的真机收集诊断，`directory` 为 Mac 上已有目录的绝对路径，调用可能持续数分钟 |
| `rotate_simulator` | `direction` 为 `left` 或 `right`，每次 90°。适用于 iOS 模拟器、Android 真机和模拟器，以及 Xcode 能读取方向的 iPhone、iPad |
| `set_simulator_posture` | 支持折叠的模拟器接受 `closed`、`partiallyOpen`、`openFlat` |
| `set_screen_size` | 传整数 `width` 与 `height` 改变屏幕尺寸，或传 `reset: true` 恢复。iOS 模拟器（iOS 27 运行时）把前台 App 移到可调整尺寸的窗口，单位为 points，App 可能限制尺寸，期间不能旋转或折叠；Android 使用 `wm size`，单位为像素。结果的 `requested_width`、`requested_height` 为请求值，`width`、`height` 为实际画面，`resized` 表示是否仍在自定义尺寸。iOS 真机不支持 |

旋转和折叠使用当前设备会话；返回的 `width`、`height` 单位为 points（Android 为像素）。用完自定义尺寸后传 `reset: true` 恢复；关闭设备会话或结束 App 中的预览时也会恢复，`release_device` 不会。改变屏幕形态前会结束目标设备上的录屏；有 MCP 录屏时，结果的 `saved_recording.local_path` 提供文件路径。下一次触摸前应重新截图。

### 模拟器开发工具

以下工具作用于已启动并就绪的 iOS 模拟器，可以在设备预览关闭时使用。多台设备并行测试时，通过 `device` 指定目标。

| 工具 | 调用示例 | 效果 |
| --- | --- | --- |
| `set_simulator_status_bar` | `{"preset":"screenshot"}` | 将状态栏固定为 9:41，便于截图。用 `{"preset":"clear"}` 清除该模拟器的所有状态栏覆盖。Android 使用系统界面演示模式（9:41、满电、满格信号、隐藏通知图标），`clear` 退出演示模式 |
| `open_simulator_url` | `{"url":"myapp://orders/42"}` | 在模拟器或 Android 设备中打开深链（Android 发送 `ACTION_VIEW` intent）。也支持 HTTPS 链接，由系统选择处理应用 |
| `send_simulator_push` | `{"bundle_id":"com.example.shop","payload":{"aps":{"alert":"订单已发货"},"order_id":"42"}}` | 向指定的已安装应用模拟一条 APNs 通知，保留 `aps` 之外的自定义字段 |

首次打开自定义 URL 时，iOS 可能询问是否在目标应用中打开。确认后可调用 `describe_ui` 或 `screenshot` 验证落地页面。推送是否显示横幅取决于应用的通知权限与前台处理方式。

### 应用沙箱文件

对就绪的 Android 真机或模拟器，先调用 `list_apps`，选择 `containerAccessible: true` 的包名作为 `bundle_id`。随后可用 `list_sandbox_files` 浏览根目录或子目录、用 `read_sandbox_file` 读取最多 64 KiB 的 UTF-8 文本、用 `download_sandbox_file` 将单个文件保存到 Mac 上尚不存在的绝对路径。Android 使用当前用户授权的 ADB 和 `run-as`，iOS 使用 CoreDevice。两者都可以在设备预览关闭时读取。

### 崩溃报告与设备日志

支持 iPhone / iPad 真机、iOS 模拟器、Android 真机和模拟器，都不需要打开设备预览。

应用闪退或卡死后，调用 `list_crash_reports`。`process` 可传 `list_apps` 返回的 Bundle ID 或包名，iOS 会同时匹配该应用的扩展；也可传 iOS 进程名，如 `SpringBoard`。新报告可能要等约 15 秒才出现。

- `kind` 可取 `crash`、`hang`、`memory`、`resource`、`panic`、`other`。默认返回除 `other`（系统统计、stackshot 等）以外的全部类型。
- iOS 应用因内存不足被系统结束时没有崩溃报告，只会出现在 `memory` 报告的 `killed` 中。`killed` 最多列出 10 个进程，传了 `process` 时只列匹配的进程。
- `read_crash_report` 用 Mac 上 Xcode 保存的系统符号还原系统库的函数名。应用自身没有符号的栈帧只有偏移量，可用 `download_crash_report` 取得 `.ips` 后结合 dSYM 符号化。
- Android 报告来自系统的 DropBox。有的厂商系统关闭了它，此时改读 `crash` 日志缓冲区，只包含崩溃，没有 ANR，设备重启后清空。

查看日志时，先调用 `start_device_logs`，再复现问题，然后用 `read_device_logs` 读取：

```json
{"name":"start_device_logs","arguments":{"process":"com.example.shop"}}
{"name":"read_device_logs","arguments":{"log_id":"…","contains":"timeout","level":"warning"}}
```

- 每行依次为时间（Mac 时区）、级别、`进程[pid]`、`subsystem:category`（Android 为 tag）和内容。
- 级别从低到高为 `debug`、`info`、`notice`、`warning`、`error`、`fault`。`warning` 只有 Android 使用，`notice` 只有 iOS 使用。
- `start_device_logs` 的 `level` 决定缓存哪些日志，Android 默认为 `debug`，iOS 默认为 `notice`。iOS 上选择 `debug` 或 `info` 会让设备上所有进程都输出这两级日志，日志量约为原来的三倍。
- `read_device_logs` 的 `contains` 和 `level` 只筛选本次读取，可以从 0 重新读取同一份缓存并换用其他条件。
- 指定应用后，应用重新启动也会继续记录，包括启动过程。Android 的系统应用（如“设置”）与其他系统进程共用 uid，会一并返回它们的日志。
- iOS 的 `print()` 输出不进入系统日志，未标记为公开的参数显示为 `<private>`。
- 每份缓存最多 20000 条，超出后丢弃最早的日志并计入 `dropped`。每台设备最多同时缓存 4 份。连续 10 分钟没有读取或设备断开后自动停止。

### 设备设置

`get_device_settings` 的 `group` 可取 `appearance`、`voice_over`、`audio`、`locations`。各组独立读取，并返回当前后端 `source`。外观值和可用选项依赖设备及 Xcode 版本，位置组返回可用的模拟位置预设。

Android 真机和模拟器的 `source` 为 `adb`，修改直接写入设备的系统设置，断开后仍然保留：`style` 对应深色主题，`text_size` 对应字体缩放（`large` 为默认的 1.0），`reduce_motion` 对应开发者选项中的“移除动画”（三个动画缩放设为 0），`increase_contrast` 对应“高对比度文字”，`color_filter` 对应色彩校正与灰度，`show_borders` 对应“显示布局边界”。Android 模拟器支持位置预设和坐标（`adb emu geo fix`），不支持 GPX 回放和 `clear`；Android 真机不支持位置模拟。

- `set_appearance` 每次写一个字段。支持 `style`、`tinted_glass`、`glass_opacity`、`text_size`、`color_filter`、`reduce_motion`、`increase_contrast`、`reduce_transparency`、`show_borders`、`voice_over`。例如 `{"style":"dark"}` 或 `{"voice_over":true}`。
- `set_audio` 可设置整数音量 `volume`（0 到 100），以及 `input`、`output`。路由使用音频组列出的设备 UID，或 `systemDefault`。
- `set_location` 可传 `preset`，也可传一对 WGS-84 坐标 `latitude`、`longitude`。传 `{"clear":true}` 恢复真实位置，同时结束 GPX 回放。
- `set_location` 传 Mac 上的绝对路径 `gpx_path` 时开始回放 GPX。默认按记录时间回放，`rate` 为倍速（0.1 到 100）；也可用 `speed_kmh` 按固定速度回放，两者只能传一个。`loop: true` 循环播放。不带时间的文件按步行速度回放。模拟器和 Xcode `devicectl` 支持路线移动的 iPhone、iPad 上，设备按分段匀速沿轨迹移动，定位会带速度和方向，健身类应用（如 Strava）依赖这些字段；否则每秒设置一次坐标，设备报告的速度为未知。返回值和 `get_device_settings` 位置组的 `route` 字段给出 `state`（`playing`、`paused`、`finished`、`failed`、`idle`）、进度、当前坐标和 `reports_speed`。设置预设或坐标会先停止回放。Android 不支持。

### 连续触摸

`touch_path` 在一个调用内保持单指接触，按顺序经过 2 到 256 个点。沿相邻点线性移动，每段平分请求时长，可重复同一点实现停留。默认时长为 0.5 秒，最长 10 秒；实际投递速度受设备影响。所有坐标在按下前完成校验。支持现有输入工具的 `pre_delay`、`post_delay` 和 `return_screen`。

```json
{"name":"touch_path","arguments":{"points":[{"x":40,"y":160},{"x":120,"y":160},{"x":120,"y":80}],"duration":0.6,"return_screen":true}}
```

### 坐标和 UI 树

- `screenshot` 返回的一个图像像素对应一个输入坐标：iOS 为 **points**，Android 为 **pixels**。
  原点为左上角，X 向右、Y 向下。坐标和截图使用同一尺寸。
- iOS 坐标为设备的**原生竖屏 framebuffer** 坐标，Android 为当前显示坐标。
  这与 sim-use 默认的方向校准 UI 坐标有区别；不要将 iOS 模拟器横屏 UI 树的 frame 直接当作截图坐标。
- Android 真机和模拟器通过 ADB 的 UI Automator 读取当前窗口。返回的 `coordinateSpace` 为
  `display-pixels`，`frame` 与当前方向的截图使用同一像素坐标系，可取控件中心作为 `tap(x, y)` 的输入。
  `type` 和 `id` 分别来自控件类名和资源 ID。`label` 优先使用内容描述，其次使用可见文本，两者不同时文本在 `value` 中。
  密码控件省略描述和文本。选择器每次重新读取 UI 树，只接受唯一且可用的匹配，点击其在屏幕内可见部分的中心；
  UI 树被截断、控件已禁用、没有 frame 或完全在屏幕外时拒绝执行。
- iOS 模拟器 `describe_ui` 的 frame 使用无障碍 UI 点坐标，`coordinateSpace` 为
  `accessibility-ui-points`。元素点击走无障碍激活，不靠猜测旋转或换算 frame。
- 元素包含 `type`、`id`、`label`、`value`、`enabled`、`frame`、`depth`。
  安全文本框不返回其值。遍历最多 500 个元素、32 层；到达上限会返回 `truncated: true`。
  读取有超时限制，不自动重启模拟器或它的无障碍服务。
- iOS 真机使用 `coordinateSpace: unavailable`，不返回 `frame` 或 `value`，未报告的启用状态省略 `enabled`。
  保留设备返回的角色名称用于 `element_type` 匹配，不通过坐标推测元素位置。
  层级查询使用 `_AXHierarchyElementsAttribute`，不移动检查器焦点，也不会为读取树主动滚动页面。
  真机读取/操作最多执行 30 秒（含排队，不含有限的清理时间）；截断树不能证明匹配唯一，因此拒绝按元素操作。
- 自绘界面、部分 WebView 和跨进程弹层可能缺失控件；UI 树不保证覆盖所有可见内容。
  缺失时查看截图；无障碍服务错误不会伪造空树或成功操作。

### iOS 真机无障碍测试

先解锁已配对、已开启开发者模式的 iPhone 或 iPad，打开待测页面。调用 `search_tools` 并传入
`{"group":"accessibility"}` 查看工具。以下示例为 `run_tool` 的参数，使用当前选中的设备。
建议先截图留存初始状态，再审计，最后检查焦点顺序，避免滚动后审计到另一屏。

```json
{"name":"audit_accessibility","arguments":{"checks":["contrast","hit_region","description"]}}
```

省略 `checks` 时运行上述三项中设备支持的检查。显式指定的项目必须全部受支持，且不能为空或重复。
返回的 `available_checks` 列出可用项目，`checks` 记录本次实际请求的项目。

| 检查项 | 复核重点 |
| --- | --- |
| `contrast` | 文字与背景色的对比度 |
| `hit_region` | 可交互元素的点击区域 |
| `description` | 辅助功能描述是否充分 |
| `element_detection` | 是否有视觉可见但辅助功能难以发现的元素 |
| `traits` | 按钮、链接等特征是否符合操作语义 |
| `text_clipped` | 文本是否被截断 |
| `dynamic_text` | 字号变化时内容是否可读、布局是否可用 |

部分检查可能临时改变字号或布局。`issue_count`、`counts` 和 `severity_counts` 统计全部问题，`issues` 最多列出 100 条。
每条包含 1-based `index`、系统分类编号 `classification`、Apple 分类标识 `code_name`、严重级别 `severity`（`error`/`warning`/`info`）、标题 `title`、详细说明 `description`、修复建议 `fix_suggestion`，并在可用时提供 `check`、`id`、原生 `rect`、解析后的数值 `frame`（`{x, y, width, height}`）、字号、前景色、背景色、计算出的 WCAG 对比度 `contrast_ratio`，以及部分不支持动态字体时的白名单字号分类 `unsupported_font_sizes`。
传入 `annotate_screenshot: true` 时，会在审计前截取当前页面并在截图上绘制带编号（`#1`、`#2`…）的彩色问题框随报告一起返回。零条问题仅说明本次检查没有发现问题。

```json
{"name":"inspect_accessibility","arguments":{"direction":"forward","limit":10}}
```

每次从首个元素向后检查，或用 `backward` 从末尾向前检查。默认最多 10 个，传 `limit: 1` 可只检查起点。
顺序取自系统 Inspector 焦点，移动时可能滚动，但不会激活元素。按顺序复核 `elements` 中的
`label`、`role`、`traits`、`hint`、`id`、`enabled` 和语音输入别名 `user_input_labels`。
`actions` 列出系统报告的操作名称，缺少操作元数据时为 `null`，不会执行这些操作。
默认不请求输入值和朗读描述；传入 `include_value: true` 或 `include_spoken: true` 可对非安全控件开启。识别到安全输入框时始终省略标签、值与朗读文本并返回 `redacted: true`。
`stop_reason: end` 表示到达另一端，`frame_available` 如实标明设备是否上报了元素坐标框（iOS 27 `axauditd` 检查属性本身不包含 Frame，可用 `navigate_accessibility` 配合 `highlight: true` 与 `return_screen: true` 截出系统高亮框）。

```json
{"name":"navigate_accessibility","arguments":{"action":"next","highlight":true,"return_screen":true}}
```

`navigate_accessibility` 在同一条独立检查通道上持续保持无障碍焦点（120 秒空闲自动清理，不触碰设置通道）：
- `first` / `last` / `next` / `previous` / `current` / `stop`：逐个移动或重读当前元素，报告 `step_index`、`at_boundary`、`moved`、`repeated`、`spoken_description`、非安全字段 `value` 以及捕获的无障碍通知。
- `point`（传 `x`、`y`，iOS points 坐标）：通过 `deviceFetchElementAtNormalizedDeviceCoordinate:` 按屏幕坐标定点检查单个元素，支持开发签名与非开发签名应用，并无缝接入后续 `next`/`previous` 导航；`return_screen: true` 时截图会同时标出检查坐标十字准星和系统原生高亮框。
- `perform_action`（传 `element_action`，如 `"Activate"`、`"Increment"`、`"Decrement"` 或自定义 Action 名称）：对当前焦点元素执行无障碍操作并返回随后捕获的公告/布局通知。按 iOS `axauditd` 权限规则，直接执行 Inspector Action 仅支持开发签名应用（`get-task-allow=true`）；非开发签名应用请改用 `voiceover_accessibility` 或坐标点击。

```json
{"name":"voiceover_accessibility","arguments":{"action":"next","wait_seconds":0.6,"return_screen":true}}
```

`voiceover_accessibility` 用于真实 VoiceOver 操作与朗读验证（支持 iOS 真机与模拟器）：
- `status` / `enable` / `disable`：读取或切换 VoiceOver（依赖 Xcode `devicectl` 支持）。
- `next`（右滑）/ `previous`（左滑）/ `activate`（双击）/ `increment`（上滑）/ `decrement`（下滑）/ `observe`（只监听不发手势）：在 VoiceOver 开启时发送真实触摸手势；iOS 真机在手势前后自动挂接 `axauditd` 事件监听，返回焦点变化、朗读文本 `spoken_description` 以及 `UIAccessibilityAnnouncementNotification` 等无障碍公告，开发签名与非开发签名应用均可用。

```json
{"name":"run_accessibility_regression","arguments":{"run_audit":true,"annotate_screenshots":true,"save_directory":"/tmp/a11y-regression"}}
```

`run_accessibility_regression` 在当前页面上自动执行多组无障碍设置回归（支持 iOS 真机与模拟器，以及 Android 真机与模拟器（使用 ADB 设置，无降低透明度，不运行原生审计）；默认覆盖基线、超大动态字体 `accessibility-extra-large` / `accessibility-extra-extra-extra-large`、增强对比度、深色模式与降低透明度，也可通过 `scenarios` 自定义最多 12 组组合）。
每组都会先从基线独立切换设置，等待页面重排后截图并可选运行原生审计与基线问题差值 `delta_vs_baseline`；后端不支持的设置项会记录在 `unsupported_settings` 并自动跳过而不中断流程。全部结束或中途失败时都会自动将已修改的设置恢复到基线值。

非开发签名应用也可以测试，具体信息取决于系统和应用暴露的内容。标签可能被截短，缺少的属性需要人工复核。
上述工具都只在显式调用时运行。`describe_ui`、侧栏自动刷新和元素选择器仍使用原有的 UI 树能力。

### 元素选择器和输入

iOS 上的 `tap` 和 `type_text` 接受以下三者之一：

```json
{"id": "login.email"}
{"label": "登录", "element_type": "Button"}
{"label_contains": "回复", "element_type": "Button"}
```

`id` 和 `label` 精确匹配，`label_contains` 为区分大小写的子串匹配；`element_type`
是可选角色过滤器。每次操作重新读取树，必须恰好匹配一个元素；已知禁用或忽略的元素会拒绝。真机无法确认启用状态时不伪造状态，激活后需验证。
找不到或匹配多项时返回候选，要求重新读取并细化选择器，不选择第一项。
选择器不能混用，`tap` 的选择器也不能与坐标或 `duration` 混用。
当前没有 sim-use 的 `@N`/列表缓存别名，也不承诺 MobileBuildMCP 的 `elementRef` 快照协议兼容。

`type_text` 在当前光标或选区输入，每次接受最多 10000 个 Unicode 码点。
iOS 模拟器仅含 US 键盘字符、换行和 Tab 时逐键输入，遵循当前输入法；包含中文、emoji 等字符时，
会将整段原文写入该模拟器的剪贴板并选择系统编辑菜单中的「粘贴」。请检查输入框内容及可能出现的粘贴确认提示。
Android 和 iOS 真机（不限系统版本）先把正文写入设备剪贴板并读回核对，再一次粘贴，
因此不受拼音等输入法组字影响；末尾的换行和 Tab 随后作为回车和 Tab 键按下，用于提交或切换焦点。
设备剪贴板会被替换为这段文字，部分输入法会把它显示为剪贴板建议。
iOS 真机由守护进程经已有设备连接调用 CoreDevice 剪贴板服务写入并读回（iOS 26.5 实测约 40 ms），
再用临时硬件键盘按下 ⌘V，整个过程在一次请求内完成，无需 Xcode 或 `devicectl` 能看到该设备；
设备不提供该服务或写入失败时不发送任何输入，最多 500 个 US 键盘字符改为逐键输入，其他文字报错。
结果说明本次是粘贴还是逐键输入；逐键输入时若设备开启了中文输入法，字母可能被组成候选词。
不支持的输入在激活文本框前拒绝。
未指定选择器时，应先点击输入框；指定选择器时，目标必须为文本输入控件。
键盘发送途中出错会释放按键和修饰键，提示先检查已输入的内容，不自动重放整段文字。

`read_clipboard` 按顺序返回剪贴板中的每个项目 `items`，包含 `text`、全文字符数 `characters` 和类型标识 `types`。
网页等富文本转换为纯文本，链接返回网址。所有项目的文字合计超过 10000 个字符时截断，并标记 `truncated: true`。
图片项目另有 `image`，说明类型、字节数和像素尺寸；前 4 张缩小到最长边 1280 像素后随结果返回（`shown: true`）。
iPhone 和 iPad 真机只读取每个项目的首选格式，一次读取的图片合计超过 32 MB 时，超出的图片只返回说明；
设备未提供数据的图片（iOS 26.5 实测单个内容超过 1 MiB 即如此）只返回类型。
剪贴板内容经通用剪贴板来自其他设备时，系统拒绝读取，工具返回错误，而不是空的 `items`。
Android 只提供文字，没有文字和系统拒绝读取都在等待 3 秒后返回空的 `items`；
读取到其他应用复制的内容时，Android 可能在屏幕上短暂提示剪贴板已被读取。
剪贴板可能含有密码等隐私内容，仅在任务需要时读取。CLI 为 `phone-use --device <设备> read-clipboard [文件夹]`，
输出全部文字，并将原始图片保存到指定文件夹。

`write_clipboard` 把 `text`（最多 10000 个字符）作为第一个项目，`images` 中的每个文件（绝对路径，最多 10 个）依次各为一个项目，
原有内容会被替换。PNG、JPEG、HEIC 和 GIF 保持原文件，TIFF 等其他格式转换为 PNG；任一文件无法读取时不改动剪贴板。
写入后会读回核对。iPhone 和 iPad 真机的单张图片不能超过 1 MiB，更大的图片自动压缩，不透明的转为 JPEG，必要时缩小尺寸，
并在结果中标记 `compressed: true`；动图压缩后只保留首帧。Android 只接受文字。需要把文字直接输入到文本框时使用 `type_text`。
CLI 为 `phone-use --device <设备> write-clipboard [图片文件…]`，不带文件时读取标准输入中的文字，长度不受 10000 个字符的限制。

示例 `tools/call` 参数：

```json
{"name": "list_devices", "arguments": {}}
{"name": "select_device", "arguments": {"device": "simulator:<UDID>"}}
{"name": "connect_device", "arguments": {}}
{"name": "describe_ui", "arguments": {"device": "simulator:<UDID>"}}
{"name": "tap", "arguments": {"device": "simulator:<UDID>", "id": "login.submit"}}
{"name": "type_text", "arguments": {"device": "simulator:<UDID>", "id": "login.email", "text": "user@example.com"}}
{"name": "gesture", "arguments": {"device": "simulator:<UDID>", "preset": "scroll-up", "duration": 0.5}}
```

### 手势和按钮

手势名与 sim-use / XcodeBuildMCP 的预设一致：

`scroll-up`、`scroll-down`、`scroll-left`、`scroll-right`、
`swipe-from-left-edge`、`swipe-from-right-edge`、`swipe-from-top-edge`、`swipe-from-bottom-edge`、
`pinch-out`、`pinch-in`。

方向表示**手指及内容移动方向**：`scroll-up` 向上拖动内容，显示下方内容（阅读顺序的下一页）。
手势根据实际屏幕尺寸计算。iOS 方向沿原生竖屏坐标轴；边缘手势的具体系统行为取决于 OS 和页面。

`pinch-out` 两指张开，在地图、照片和网页中放大；`pinch-in` 两指并拢，缩小。两指位于过中心点的斜线上：

- `scale`：结束与开始时两指距离之比。`pinch-out` 大于 1、不超过 10，默认 2；`pinch-in` 为 0.1 到 1（不含 1），默认 0.5。
  这是手指的比例，App 实际缩放多少由它自己决定。
- `center_x`、`center_y`：两指之间的中心，要一起提供，默认屏幕中央。指向要缩放的内容。
- `radius`：开始时每指到中心的距离，使用截图坐标。默认尽量占满屏幕宽度；要缩放的视图较小、两指需要都落在它里面时再指定。

```json
{"name": "gesture", "arguments": {"preset": "pinch-out", "scale": 2, "center_x": 196, "center_y": 278}}
```

旋转、双指平移、双指点按等其他多指手势用 `touch_path` 的 `fingers`，每指 2 个以上的点，合计最多 256 个。所有手指同时按下、
各自走完轨迹、同时抬起，每指都用满 `duration`；重复同一个点表示停住。中途失败时所有手指都会抬起。

```json
{"name": "touch_path", "arguments": {"duration": 0.3, "fingers": [
  [{"x": 150, "y": 400}, {"x": 150, "y": 250}],
  [{"x": 250, "y": 400}, {"x": 250, "y": 250}]]}}
```

`list_devices` 的 `max_touches` 是设备同时支持的手指数：iPhone 和 iPad 真机 5，iOS 模拟器 2，Android 10。超过时在发送输入前拒绝。
多指轨迹从屏幕边缘开始时，不会触发 iOS 的系统边缘手势。

`list_devices` 的 `buttons` 列出每台设备实际有的按钮，按它选择即可；设备没有的按钮会在发送输入前拒绝，并在错误里列出可用的按钮。

| 按钮 | 作用 | 适用设备 |
| --- | --- | --- |
| `home`、`lock`、`volume-up`、`volume-down` | 主屏幕、锁屏 / 唤醒、音量 | 全部；`side-button` 等同 `lock` |
| `back`、`recents` | 返回、应用切换 | Android |
| `siri` | 唤起 Siri | iPhone、iPad |
| `action` | 操作按钮，默认按住 0.6 秒以执行用户为它设置的功能（例如切换静音） | iPhone 15 Pro 及之后的机型，iPhone Duo 除外 |
| `camera-control` | 相机控制（拍照键）：打开相机，在相机中按下快门 | iPhone 16 及之后的真机，16e、17e 除外；模拟器不响应，因此不列出 |
| `screenshot` | 设备自己的系统截屏 | Android，以及没有 Home 键的 iPhone、iPad |

`action` 少于 0.4 秒的短按只显示当前设置，不执行。手机静置时第一次按 `camera-control` 可能只提示「再次按下打开相机」，再按一次才会打开。
`screenshot` 触发设备自己的系统截屏：图片存入设备相册，应用会收到截屏通知（例如弹出截屏分享面板）。
iPhone 和 iPad 同时按侧边键（顶部按钮）与音量加，Android 发送系统截屏键。只想查看画面时用 `screenshot` 工具，它不会触发这些行为。
该按钮不接受 `duration`；带 Home 键的 iPhone、iPad 不支持，会在按键前拒绝。
组合键用 `buttons` 代替 `button`，至少两个且不重复，例如 iPhone 截屏是 `["side-button", "volume-up"]`，Android 截屏是 `["side-button", "volume-down"]`。
按给出的顺序按下，一起按住，再按相反顺序松开；默认 iOS 按住 0.1 秒，Android 0.6 秒。`screenshot` 本身就是组合键，不能放进 `buttons`。
iPhone 的侧边键加任一音量键按住 2 秒会出现关机滑块，之后可能需要输入密码解锁；超过 3 秒会被拒绝，因为继续按住会拨打紧急求助电话。
带 Home 键的 iPhone、iPad 会把锁屏键加 Home 键当成两次单独按键并锁屏，因此这个组合也会被拒绝。
暂不提供 sim-use 的 Apple Pay 双击按钮。

## 调试 iPhone 上的网页

在 iPhone 的「设置 → App → Safari → 高级」开启「网页检查器」，打开目标网页。App 内的 WKWebView 需要允许检查。使用同一个 `device` 调用以下工具。

1. 用 `list_web_pages` 按标题、URL 或 bundle ID 找到页面，将其 `page_id` 传给 `attach_web_page`。
2. 用返回的 `session_id` 调用 `evaluate_web_javascript`。例如传入 `document.title` 读取标题，或传入 `({title: document.title, width: innerWidth})` 获取对象。求值同步返回，表达式上限为 8192 个 UTF-8 字节，结果上限为 32 KiB。
3. 操作页面后调用 `read_web_console`。首次从 0 开始，再用 `next_cursor` 续读。`has_more` 表示还有下一批，`dropped` 表示该游标之后已被淘汰的条数。每个会话保留最近 256 个事件，可能包含 WebKit 在附加时回放的日志。
4. 完成后用 `detach_web_page` 释放该页面的会话。不同页面可以同时连接。页面关闭或设备重连后，重新枚举并附加。

网页调试区默认收起。在 PhoneUse 中选择真机，打开侧边面板的「网页调试」，再点目标页面。默认使用 Chrome DevTools，面板会通过 HTTPS 加载协议桥对应版本的 Chromium 官方前端。调试命令通过 Mac 本地的 Unix socket 发往设备。离线时可在页面列表上方选择「WebKit」，使用 macOS 自带的网页检查器。Chrome 面板可用的功能取决于 WebKit 目标和 CDP 协议桥。

面板悬浮在设备旁有空余的一侧：竖屏设备停靠在右侧，横屏设备停靠在下方，设备画面不被遮挡。拖动面板朝向设备的边缘可调整宽度或高度；停靠在右侧时，宽度与其他页签相同。设备旋转时面板随之换边，当前页面和调试连接保持不变。点右上角的「在独立窗口中打开」可移出面板，点「停靠到主窗口」或关闭独立窗口可放回原位。当前页面和调试会话随面板移动。UI 和 MCP 共用页面的断点、脚本暂停等状态，断开面板后，已连接的 MCP 会话仍可使用。

### 使用官方 Chrome DevTools MCP

标准 `phone-use` 配置同时提供设备工具和官方 Chrome DevTools 网页工具。已配置的客户端更新 PhoneUse 后，重新连接 MCP 即可刷新工具目录。PhoneUse.app 内置 Apple silicon 版 Node.js 和固定版本的 `chrome-devtools-mcp`，首次调用也从应用包直接启动。工具发现可在未连接 iPhone 时完成。

1. 调用 `chrome_list_pages`，从结果选择页面的数字编号。多台就绪的 iOS 真机同时连接时，在 MCP 启动参数中设置 `["--device", "设备 UDID"]`。可以用 `--page` 加上 `list_web_pages` 给出的 WebKit 页面 ID 限定目标。
2. 将数字编号作为 `pageId` 传给 `chrome_evaluate_script`、`chrome_list_console_messages` 或 `chrome_list_network_requests`。
3. 用 `chrome_take_snapshot` 读取主文档的无障碍树，再用 `chrome_click` 点击快照中的 `uid`。节点失效时重新取快照。工具会话与网页调试面板可以同时连接同一个网页。

原有的独立入口 `phone-use-mcp chrome-devtools` 也使用内置运行时，并保留上游原始工具名。两个入口均关闭使用统计、更新检查和 CrUX 查询。

官方工具目录由上游提供。iOS 端的执行能力取决于 WebKit 和协议转换，例如创建浏览器上下文、创建或关闭标签页、Chromium 专用性能分析均有平台限制。[官方项目与工具说明](https://github.com/ChromeDevTools/chrome-devtools-mcp)

### WebKit 协议

`describe_web_protocol` 读取 Mac 自带的 Safari 协议声明，返回所选声明文件及 iOS 版本。省略 `domain` 获取目录，传入 `Debugger`、`Network` 或 `Timeline` 等域名可查询签名。设备对命令的实际回复决定可用性。`send_web_command` 也能发送目录尚未收录的命令。页面列表的 `kind` 区分网页、JSContext 等目标，可用域因目标而异。

例如，查看网络响应时依次调用以下工具。

1. `start_web_network` 开始采集。重现操作后用 `read_web_events` 传入 `domain: "Network"`，从事件参数中取得 `requestId`。
2. 等到对应的 `Network.loadingFinished` 后，调用 `get_web_response_body` 并传入该 `request_id`。`base64Encoded` 标明响应体的编码方式。
3. 若返回 `data_id`，从偏移 0 调用 `read_web_data`，沿 `next_offset` 读取到 `length`，拼接全部 `text` 后解析 JSON。该方式同样适用于 DOM、堆快照等大结果。每个会话最多缓存 64 份大结果，总计 64 MiB。

`send_web_command` 的 `params` 是 JSON 对象，上限为 24 KiB。默认目标是当前页面，`Browser` 和 `Target` 域默认走页面的根连接。也可用 `target: "root"` 或传入 `Target.targetCreated` 事件中的目标 ID。通常先启用相应的域，再执行操作及读取事件。例如发送 `Debugger.enable` 后，可用 `read_web_events` 查看脚本及暂停事件，再调用 `Debugger.resume`。协议事件与控制台日志各保留最近 256 条，游标独立。超过 30 秒仍无回复时，工具会报告超时，已送达的命令可能已执行。

常用操作参考了 [Chrome DevTools MCP 工具目录](https://github.com/ChromeDevTools/chrome-devtools-mcp/blob/main/docs/tool-reference.md)。设备端方法和参数使用 [WebKit Inspector 协议](https://github.com/WebKit/WebKit/tree/main/Source/JavaScriptCore/inspector/protocol)。

## 调试 Android 上的网页

Android 设备和模拟器无需额外设置：守护进程通过 ADB 查找设备上名为 `*_devtools_remote*` 的抽象 socket，经 `adb forward` 转发到 Mac 回环端口后，直接使用 Chrome DevTools Protocol（CDP）。可调试的目标包括 Chrome 及其他 Chromium 浏览器的标签页、Service Worker，以及调用了 `WebView.setWebContentsDebuggingEnabled(true)` 的应用内 WebView（debuggable 构建默认开启）。

- `list_web_pages` 返回的 `page_id` 形如 `chrome_devtools_remote/<目标 ID>`，`bundle_id` 是应用包名，`kind` 为 `page`、`service-worker`、`worker` 或 `other`。Chromium 允许多个调试客户端同时连接同一目标，`attached` 始终为 `false`。
- `attach_web_page`、`read_web_console`、`evaluate_web_javascript`、`read_web_events`、`read_web_data` 和 `detach_web_page` 的用法与 iOS 相同。每个会话独占一条 CDP 连接，附加时启用 `Runtime` 和 `Log` 域，Chromium 会回放已有控制台日志。控制台行号与列号从 1 开始。
- `send_web_command` 发送 CDP 命令。`target` 可省略或传 `root`，也可传 `Target.attachToTarget`（`flatten: true`）返回的 `sessionId`，以操作 iframe、Worker 等子目标。首次发送 `CSS.*` 命令时会自动启用 `DOM` 和 `CSS` 域。
- `describe_web_protocol` 读取设备浏览器 `/json/protocol` 发布的协议目录。部分 WebView 不提供该目录，此时参考 [Chrome DevTools Protocol 文档](https://chromedevtools.github.io/devtools-protocol/)，`send_web_command` 仍可发送任意命令。

在 PhoneUse 中选中 Android 设备后，「网页调试」面板固定使用 Chrome DevTools，加载与 iOS 面板相同的固定版本官方前端（较新的前端在 WKWebView 中无法渲染元素树），CDP 在这些版本之间保持兼容；WebKit 检查器不适用于 Android。面板与 MCP 会话各自连接，断点、暂停等调试状态由 Chromium 在各客户端间同步。空闲 60 秒且没有会话后，守护进程会移除它创建的 ADB 转发。独立的 `chrome-devtools` MCP 入口目前仍只支持 iOS 真机。

## 兼容与边界

完整目录使用新名称，直接调用仍可使用旧名称：

| 旧调用 | 新调用 |
| --- | --- |
| `get_screen` | `screenshot` |
| `press_button` | `button` |
| `swipe.from_x/from_y/to_x/to_y` | `start_x/start_y/end_x/end_y` |
| `long_press/swipe.duration_ms` | `duration`，将毫秒换算为秒 |
| `app_switch`、`volume_up`、`volume_down` 按钮值 | `recents`、`volume-up`、`volume-down` |

另接受 `ui` 和 `snapshot_ui` 作为 `describe_ui` 的调用别名，但不实现其他工具的完整协议。
新旧坐标字段或新旧时长字段不能同时提交；错误类型、超范围、未知参数不会被静默忽略。

iOS 真机的 UI 树和元素定位需要设备已配对、解锁、启用开发者模式，并且前台应用为
**开发签名（`get-task-allow=true`）**。系统、App Store、TestFlight 和分发签名应用不支持此层级接口，
继续使用截图及坐标操作。PhoneUse 复用现有 RSD 隧道和 Developer Disk Image；无需安装额外 Runner。

真机 `type_text` 的 ⌘V、回车和逐键输入使用当前依赖提供的临时 Universal HID 键盘。
iOS 27+ 需要屏幕流认证，PhoneUse 复用已有屏幕流，不停止其他消费者的流；更早的系统无需屏幕流即可接受该键盘（已在 iOS 26.5 真机验证）。
临时硬件键盘可能暂时收起屏幕键盘，结束时释放按键并关闭键盘连接。
不指定选择器时可向已聚焦输入框发送按键；指定选择器仍受开发签名限制。发送失败不自动重试。
Android 可用 `describe_ui` 或截图定位，选择器或像素坐标点击；`type_text` 带选择器时先点击该输入框，
文字经 scrcpy 控制通道写入剪贴板并读回核对，再发送粘贴键（需要 Android 7+）。
Framework 不依赖 MCP 或第三方工具。

## 参考来源

研究日期：2026-11-17。上游定义会变化，因此这是语义对齐，不是整个 API 的替代实现。

- [sim-use](https://github.com/lycorp-jp/sim-use)，本机 0.16.0 的 `--help` 和技能文档。
- [MobileBuildMCP UI automation](https://github.com/getsentry/MobileBuildMCP/tree/2998ac77ebbca59544e88a27f34bfb830db9d924/src/mcp/tools/ui-automation)。
  当前 `tap/swipe/type_text` 基于元素引用，且 `long_press.duration` 使用毫秒；
  PhoneUse 统一采用 sim-use 的秒语义，避免同名参数在不同操作间换单位。
- [Meta idb 对 CoreSimulator 无障碍桥接的说明](https://github.com/meta/idb/blob/v1.1.0/FBSimulatorControl/Commands/FBSimulatorAccessibilityCommands.m)。
  PhoneUse 使用独立的运行时桥接实现，没有引入 idb framework。

## 验证

离线回归：`swift test`。它验证工具分发、兼容参数、坐标换算、无效输入、设备歧义、
平台限制、选择器匹配和键盘映射；不代表实际设备输入成功。

已启动模拟器的只读检查：

```sh
PHONEUSE_SIMULATOR_UDID=<UDID> swift test --filter UIAutomationTests.testLiveSimulatorAccessibility
```

输入检查必须另外显式启用，并先在测试模拟器打开“设置”首页。测试会进入“通用”、返回、
在搜索框键入 `424242`，再从新的 UI 树确认精确字段值；同时检查原生坐标点击。普通回归不会操作设备：

```sh
PHONEUSE_SIMULATOR_UDID=<UDID> PHONEUSE_LIVE_UI_ACTIONS=1 swift test --filter UIAutomationTests.testLiveSimulatorInteractions
```


真机只读集成检查（先解锁并打开开发签名应用，普通测试不会连接设备）：

```sh
PHONEUSE_PHYSICAL_UDID=<UDID> PHONEUSE_PHYSICAL_CONNECTION=usb \
PYTHONPATH=Daemon .venv-daemon/bin/python -m unittest discover -s Daemon/tests -p test_ios_ui.py -k test_live_physical_hierarchy -v
```

无线设备可将 connection 设为 `network`，需要 PhoneUse 已有可用的配对通道。
该检查只验证层级读取，不代表元素激活、文字送达或 macOS 侧边栏视觉效果已验证。
