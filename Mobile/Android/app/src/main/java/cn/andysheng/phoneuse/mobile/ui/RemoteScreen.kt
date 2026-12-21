package cn.andysheng.phoneuse.mobile.ui

import android.content.Context
import android.os.SystemClock
import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.RotateLeft
import androidx.compose.material.icons.automirrored.outlined.RotateRight
import androidx.compose.material.icons.automirrored.outlined.VolumeDown
import androidx.compose.material.icons.automirrored.outlined.VolumeOff
import androidx.compose.material.icons.automirrored.outlined.VolumeUp
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.BarChart
import androidx.compose.material.icons.outlined.CameraAlt
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.Circle
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.ContentPaste
import androidx.compose.material.icons.outlined.DesktopAccessDisabled
import androidx.compose.material.icons.outlined.FiberManualRecord
import androidx.compose.material.icons.outlined.FilterNone
import androidx.compose.material.icons.outlined.Fullscreen
import androidx.compose.material.icons.outlined.FullscreenExit
import androidx.compose.material.icons.outlined.Keyboard
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material.icons.outlined.KeyboardHide
import androidx.compose.material.icons.outlined.LibraryAdd
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.MoreHoriz
import androidx.compose.material.icons.outlined.NightsStay
import androidx.compose.material.icons.outlined.PictureInPictureAlt
import androidx.compose.material.icons.outlined.ScreenRotation
import androidx.compose.material.icons.outlined.SignalWifiStatusbarConnectedNoInternet4
import androidx.compose.material.icons.outlined.Stop
import androidx.compose.material.icons.outlined.ViewAgenda
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.edit
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import cn.andysheng.phoneuse.mobile.connection.LayoutChoice
import cn.andysheng.phoneuse.mobile.connection.MacConnection
import cn.andysheng.phoneuse.mobile.connection.StreamStats
import cn.andysheng.phoneuse.mobile.ui.theme.PhoneUseColors
import cn.andysheng.phoneuse.remote.ClientMessage
import cn.andysheng.phoneuse.remote.RemoteRotation
import kotlinx.coroutines.delay

private class Button(val name: String, val title: String, val icon: ImageVector)

private val navigationButtons = listOf(
    Button("back", "返回", Icons.AutoMirrored.Filled.ArrowBack),
    Button("home", "主屏幕", Icons.Outlined.Circle),
    Button("app_switch", "最近使用", Icons.Outlined.FilterNone),
)

private val hardwareButtons = listOf(
    Button("volume_up", "提高音量", Icons.AutoMirrored.Outlined.VolumeUp),
    Button("volume_down", "降低音量", Icons.AutoMirrored.Outlined.VolumeDown),
    Button("lock", "锁定", Icons.Outlined.Lock),
)

private const val FULL_SCREEN_KEY = "remoteScreenFullScreen"

/** What the screen's controls do, shared by the button row, the side rail and the floating ball's menu. */
private class ScreenActions(
    val connection: MacConnection,
    val pictureInPicture: PictureInPicture,
    val keyboard: Boolean,
    val setKeyboard: (Boolean) -> Unit,
    val setFullScreen: (Boolean) -> Unit,
    val addDevices: () -> Unit,
    val closeMenu: () -> Unit,
) {
    val screen get() = connection.screen
    val capabilities get() = screen?.capabilities
    val isOpen get() = connection.state == MacConnection.State.Connected && capabilities != null && screen?.closedReason == null
    val showsSeveral get() = connection.showsSeveral
    val canAdd get() = connection.canShowSeveral && connection.state == MacConnection.State.Connected
    val canPlaySound get() = connection.canPlayAudio && capabilities?.audio == true
    val soundPlaying get() = connection.audioDeviceID != null && connection.audioDeviceID == screen?.deviceID
    val buttons get() = capabilities?.buttons.orEmpty()
    val hasPicture get() = isOpen && screen?.deviceID?.let { it in connection.videoSizes } == true
    /** Picture in Picture shows one device, so it is offered only while one is shown. */
    val showsPictureInPicture get() = pictureInPicture.isPossible && (pictureInPicture.isActive || (!showsSeveral && hasPicture))

    fun toggleKeyboard() {
        val capabilities = capabilities
        when {
            keyboard -> setKeyboard(false)
            capabilities?.keyboard == true -> setKeyboard(true)
            capabilities != null -> connection.notify(capabilities.keyboardUnavailableReason ?: "这台设备不支持键盘输入")
        }
    }

    fun press(name: String) = connection.send(ClientMessage.Press(name))
    fun screenshot() = connection.send(ClientMessage.Screenshot)
    fun toggleRecording() = if (connection.isRecording) connection.stopRecording() else connection.startRecording()

    /** Shrinks the devices into small windows over the device list, to start or open more. */
    fun minimize() {
        setKeyboard(false)
        closeMenu()
        connection.minimize()
    }

    fun chooseLayout(choice: LayoutChoice) {
        setKeyboard(false)
        closeMenu()
        connection.setLayout(choice)
    }

    /** Closes the stage, or the large device, leaving any others in their small windows. */
    fun close() {
        setKeyboard(false)
        closeMenu()
        val screen = screen
        if (connection.isStaged || !showsSeveral) connection.closeScreen()
        else if (screen != null) connection.stopShowing(screen.deviceID)
    }

    fun closeAll() {
        setKeyboard(false)
        closeMenu()
        connection.closeScreen()
    }
}

/**
 * The device's live screen with the other shown devices in a stack of small windows, or any number
 * of devices on the stage, with hardware buttons, keyboard, clipboard, sound, rotation, screenshots
 * and recording. Controls act on the focused device. Full screen puts the picture edge to edge with
 * every action behind a floating ball; otherwise the picture sits between a header and a row of
 * buttons, or beside a rail when the phone is turned.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun RemoteScreen(connection: MacConnection, showList: () -> Unit) {
    val context = LocalContext.current
    val preferences = remember { context.getSharedPreferences("phoneuse", Context.MODE_PRIVATE) }
    val configuration = LocalConfiguration.current
    val tablet = configuration.smallestScreenWidthDp >= 600
    // A tablet starts with its buttons in sight, where a pointer and keyboard look for them.
    var fullScreen by remember { mutableStateOf(preferences.getBoolean(FULL_SCREEN_KEY, !tablet)) }
    var keyboard by remember { mutableStateOf(false) }
    var menuOpen by remember { mutableStateOf(false) }
    var addingDevices by remember { mutableStateOf(false) }
    val pictureInPicture = rememberPictureInPicture()
    val actions = ScreenActions(
        connection, pictureInPicture, keyboard,
        setKeyboard = { keyboard = it },
        setFullScreen = {
            keyboard = false
            menuOpen = false
            fullScreen = it
            preferences.edit { putBoolean(FULL_SCREEN_KEY, it) }
        },
        addDevices = {
            keyboard = false
            menuOpen = false
            addingDevices = true
        },
        closeMenu = { menuOpen = false },
    )
    val screen = connection.screen
    val isOpen = actions.isOpen
    val hasPicture = actions.hasPicture
    val showsBall = hasPicture || (connection.showsSeveral && connection.state == MacConnection.State.Connected)

    BackHandler {
        when {
            keyboard -> keyboard = false
            menuOpen -> menuOpen = false
            else -> actions.minimize()
        }
    }
    SystemBars(fullScreen = fullScreen || pictureInPicture.isActive)
    LaunchedEffect(isOpen) { if (!isOpen) keyboard = false }
    LaunchedEffect(connection.focusedID, connection.layoutChoice) { keyboard = false }
    LaunchedEffect(fullScreen && showsBall) { if (!(fullScreen && showsBall)) menuOpen = false }
    LaunchedEffect(pictureInPicture.isActive) {
        if (pictureInPicture.isActive) {
            keyboard = false
            menuOpen = false
        }
    }
    // Leaving the app with one device's picture moves it into a window over other apps.
    val size = screen?.deviceID?.let { connection.videoSizes[it] }
    LaunchedEffect(hasPicture && !connection.showsSeveral, size) {
        pictureInPicture.update(hasPicture && !connection.showsSeveral, size?.width ?: 0, size?.height ?: 0)
    }

    if (pictureInPicture.isActive) {
        // The window shows the picture alone; touches open the app again.
        Box(Modifier.fillMaxSize().background(Color.Black)) {
            if (screen != null) MainPicture(connection, screen, interactive = false)
        }
        return
    }

    BoxWithConstraints(Modifier.fillMaxSize().background(PhoneUseColors.screenBackground)) {
        val landscape = maxWidth > maxHeight
        val sideControls = !tablet && landscape
        Workspace(connection, actions, fullScreen, sideControls, tablet)
        if (fullScreen) {
            StatusLayer(connection, actions, fullScreen = true, showsBall = showsBall,
                        modifier = Modifier.windowInsetsPadding(WindowInsets.safeDrawing))
        }
        AnimatedVisibility(visible = fullScreen && menuOpen, enter = fadeIn(), exit = fadeOut()) {
            // The picture stays still under the menu; tapping outside closes it.
            Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.3f))
                    .clickable(interactionSource = remember { MutableInteractionSource() }, indication = null) { menuOpen = false })
        }
        if (fullScreen && showsBall) {
            FloatingBall(
                title = if (keyboard) "收起键盘" else "设备操作",
                keyboard = keyboard,
                hidden = menuOpen,
                modifier = Modifier.windowInsetsPadding(WindowInsets.safeDrawing),
            ) {
                if (keyboard) keyboard = false else menuOpen = true
            }
            AnimatedVisibility(
                visible = menuOpen, enter = fadeIn() + scaleIn(initialScale = 0.9f), exit = fadeOut() + scaleOut(targetScale = 0.9f),
                modifier = Modifier.align(Alignment.Center).windowInsetsPadding(WindowInsets.safeDrawing).padding(12.dp),
            ) {
                MenuPanel(connection, actions, columns = menuColumns(actions, landscape))
            }
        }
        AnimatedVisibility(
            visible = connection.notice != null, enter = fadeIn(), exit = fadeOut(),
            modifier = Modifier.align(Alignment.BottomCenter).windowInsetsPadding(WindowInsets.safeDrawing)
                .padding(bottom = if (fullScreen) 24.dp else 84.dp),
        ) {
            NoticeBar(connection.notice ?: "")
        }
        RemoteKeyboard(
            shown = keyboard && isOpen,
            imeVisible = WindowInsets.isImeVisible,
            onText = connection::type,
            onKey = { connection.send(ClientMessage.Key(it)) },
            onPaste = connection::pasteToDevice,
            onDismissed = { keyboard = false },
            modifier = Modifier.size(1.dp),
        )
    }

    if (addingDevices) {
        AddDevicesSheet(connection, dismiss = { addingDevices = false }, showList = showList)
    }
}

/** The picture stays on while devices are shown; the status bar goes away, and the navigation bar too in full screen. */
@Composable
private fun SystemBars(fullScreen: Boolean) {
    val view = LocalView.current
    val window = LocalActivity.current?.window
    DisposableEffect(Unit) {
        view.keepScreenOn = true
        val controller = window?.let { WindowCompat.getInsetsController(it, view) }
        val light = controller?.isAppearanceLightStatusBars
        val lightNavigation = controller?.isAppearanceLightNavigationBars
        controller?.isAppearanceLightStatusBars = false
        controller?.isAppearanceLightNavigationBars = false
        controller?.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        onDispose {
            view.keepScreenOn = false
            controller?.show(WindowInsetsCompat.Type.systemBars())
            light?.let { controller.isAppearanceLightStatusBars = it }
            lightNavigation?.let { controller.isAppearanceLightNavigationBars = it }
        }
    }
    LaunchedEffect(fullScreen) {
        val controller = window?.let { WindowCompat.getInsetsController(it, view) } ?: return@LaunchedEffect
        controller.hide(WindowInsetsCompat.Type.statusBars())
        if (fullScreen) controller.hide(WindowInsetsCompat.Type.navigationBars())
        else controller.show(WindowInsetsCompat.Type.navigationBars())
    }
}

/** The picture between a header and a row of buttons, beside a rail when turned, or alone across the whole screen. */
@Composable
private fun Workspace(connection: MacConnection, actions: ScreenActions, fullScreen: Boolean, sideControls: Boolean, tablet: Boolean) {
    val staged = connection.isStaged
    // One device fills the screen; several keep their outlines inside the safe area.
    val insets = if (!fullScreen || staged) Modifier.windowInsetsPadding(WindowInsets.safeDrawing) else Modifier
    Column(Modifier.fillMaxSize().then(insets)) {
        if (!fullScreen && (!sideControls || tablet)) Header(connection, actions, tablet)
        if (!fullScreen && connection.isGridStage) DeviceBar(connection)
        Row(Modifier.weight(1f).fillMaxWidth()) {
            Box(Modifier.weight(1f).fillMaxHeight()) {
                Canvas(connection)
                if (!fullScreen) StatusLayer(connection, actions, fullScreen = false, showsBall = false)
                // The other devices float over the picture, clear of the header and buttons.
                if (connection.layout == MacConnection.Layout.FOCUSED && connection.showsSeveral) {
                    val windowInsets = if (fullScreen && !staged) Modifier.windowInsetsPadding(WindowInsets.safeDrawing) else Modifier
                    FloatingWindowsLayer(connection, windowInsets)
                }
            }
            if (!fullScreen && sideControls) SideBar(connection, actions)
        }
        if (!fullScreen && !sideControls && actions.isOpen) ControlRow(connection, actions)
    }
}

/** The pictures in the current layout; each device has one picture at a time. */
@Composable
private fun Canvas(connection: MacConnection) {
    val screen = connection.screen
    Box(Modifier.fillMaxSize().background(Color.Black)) {
        when {
            connection.isStaged && connection.state != MacConnection.State.Connected -> screen?.let { ScreenState(connection, it, null) }
            // The screen is going away; the small windows over the device list show the devices.
            connection.layout == MacConnection.Layout.WINDOWS -> Unit
            connection.isGridStage -> EqualStage(connection, Modifier.fillMaxSize())
            connection.isPrimaryStage -> PrimaryStage(connection, Modifier.fillMaxSize()) {
                screen?.let { MainPicture(connection, it) }
            }
            screen != null -> MainPicture(connection, screen)
        }
    }
}

/** The focused device's picture with its status, alone or as the stage's large device. */
@Composable
private fun MainPicture(connection: MacConnection, screen: MacConnection.Screen, interactive: Boolean = true) {
    key(screen.deviceID) {
        val video = rememberDeviceVideo(connection, screen.deviceID)
        Box(Modifier.fillMaxSize().background(Color.Black), contentAlignment = Alignment.Center) {
            if (screen.isOpen) DeviceVideoView(connection, video, Modifier.fillMaxSize(), interactive = interactive)
            ScreenState(connection, screen, video)
            val locked = video.hasPicture && connection.isLocked(screen.deviceID) && !connection.isDisplayOff(screen.deviceID)
            if (locked) LockedBadge(modifier = Modifier.align(Alignment.TopCenter).padding(top = 12.dp))
        }
    }
}

/** What covers the focused device's picture: the link or the device not ready, or no picture yet. */
@Composable
private fun ScreenState(connection: MacConnection, screen: MacConnection.Screen, video: DeviceVideo?) {
    val state = connection.state
    val reason = screen.closedReason
    val title: String
    var detail: String? = null
    var icon: ImageVector? = null
    var action: Pair<String, () -> Unit>? = null
    when {
        state is MacConnection.State.Failed -> {
            title = "远程控制已暂停"
            detail = state.message
            icon = Icons.Outlined.SignalWifiStatusbarConnectedNoInternet4
            action = "重新连接" to connection::connect
        }
        state == MacConnection.State.Connecting -> {
            title = "正在连接 Mac"
            detail = connection.hostName
        }
        reason != null -> {
            title = "设备画面已关闭"
            detail = reason.takeIf { it != "设备画面已关闭" }
            icon = Icons.Outlined.DesktopAccessDisabled
            action = "重新打开" to { connection.reopen(screen.deviceID) }
        }
        screen.isOpening -> {
            title = "正在打开设备画面"
            detail = screen.name
        }
        connection.isDisplayOff(screen.deviceID) -> {
            // Covers the last picture, which is out of date while the display is off.
            val locked = connection.isLocked(screen.deviceID)
            title = "屏幕已关闭"
            detail = if (locked) "设备已锁定" else "设备屏幕亮起后显示画面"
            icon = if (locked) Icons.Outlined.Lock else Icons.Outlined.NightsStay
            if (screen.capabilities?.wake == true) action = "唤醒屏幕" to { connection.wake(screen.deviceID) }
        }
        video != null && !video.hasPicture -> return FirstFrameStatus(connection, screen)
        else -> return
    }
    Box(Modifier.fillMaxSize().background(Color.Black), contentAlignment = Alignment.Center) {
        ScreenStatus(title, detail = detail, icon = icon, action = action)
    }
}

/**
 * A quiet screen may send just one key frame before the view is ready. Request a fresh one while
 * waiting for the first picture; a still picture needs no traffic.
 */
@Composable
private fun FirstFrameStatus(connection: MacConnection, screen: MacConnection.Screen) {
    var delayed by remember(screen.deviceID, screen.stream) { mutableStateOf(false) }
    LaunchedEffect(screen.deviceID, screen.stream) {
        delay(700)
        connection.requestKeyFrame()
        delay(5000)
        delayed = true
    }
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        ScreenStatus(
            if (delayed) "暂未收到画面" else "正在接收画面",
            detail = if (delayed) "请检查 Mac 上的设备是否仍在显示画面。" else null,
            icon = if (delayed) Icons.Outlined.DesktopAccessDisabled else null,
            action = if (delayed) "重新打开" to { connection.reopen(screen.deviceID) } else null,
        )
    }
}

/** Status over the picture: the recording, the agent at work and the streaming figures. Only the recording takes touches. */
@Composable
private fun StatusLayer(connection: MacConnection, actions: ScreenActions, fullScreen: Boolean, showsBall: Boolean,
                        modifier: Modifier = Modifier) {
    Column(modifier.fillMaxWidth().padding(top = if (fullScreen) 4.dp else 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(Modifier.padding(horizontal = 10.dp), horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            // Without the ball, full screen still needs a way back.
            if (fullScreen && !showsBall) LeadingButton(actions, onPicture = true)
            connection.recordingStartedAt?.let { RecordingIndicator(it, connection::stopRecording) }
        }
        // With every device the same size, each pane shows its own agent.
        val occupant = connection.occupant(connection.screen?.deviceID)
        if (!connection.isGridStage && actions.isOpen && occupant != null) {
            AgentBanner(occupant, Modifier.padding(horizontal = 12.dp).align(Alignment.CenterHorizontally))
        }
        if (actions.hasPicture && connection.showsStatistics) {
            StatsHud(connection.stats, connection.overUSB, Modifier.padding(horizontal = 8.dp))
        }
    }
}

/** Shows a recording is running and how long; tapping it stops and saves the recording. */
@Composable
fun RecordingIndicator(startedAt: Long, stop: () -> Unit) {
    var now by remember { mutableLongStateOf(SystemClock.elapsedRealtime()) }
    LaunchedEffect(startedAt) {
        while (true) {
            now = SystemClock.elapsedRealtime()
            delay(1000 - (now - startedAt) % 1000)
        }
    }
    val seconds = ((now - startedAt) / 1000).coerceAtLeast(0)
    Row(
        Modifier.heightIn(min = 44.dp).clip(CircleShape).clickable(onClickLabel = "停止录屏并存入相册", onClick = stop)
            .semantics { contentDescription = "正在录屏" },
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Row(
            Modifier.height(32.dp).background(Color.Black.copy(alpha = 0.68f), CircleShape).border(1.dp, Color.Red.copy(alpha = 0.7f), CircleShape)
                .padding(horizontal = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(7.dp),
        ) {
            Box(Modifier.size(9.dp).background(Color.Red, CircleShape))
            Text("%d:%02d".format(seconds / 60, seconds % 60), color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.SemiBold,
                 fontFamily = FontFamily.Monospace)
            Icon(Icons.Outlined.Stop, null, tint = Color.White, modifier = Modifier.size(12.dp))
        }
    }
}

@Composable
private fun StatsHud(stats: StreamStats, overUSB: Boolean, modifier: Modifier = Modifier) {
    val latency = stats.latencyMs
    val latencyColor = when {
        latency == null -> Color.White.copy(alpha = 0.6f)
        latency < 25 -> Color(0xFF4ADE80)
        latency < 60 -> Color(0xFFFACC15)
        else -> Color(0xFFF87171)
    }
    Column(modifier.background(Color.Black.copy(alpha = 0.62f), RoundedCornerShape(8.dp)).padding(horizontal = 8.dp, vertical = 5.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Text("%.0f fps".format(stats.fps), color = Color.White, fontSize = 11.sp, fontWeight = FontWeight.SemiBold,
                 fontFamily = FontFamily.Monospace)
            Text("·", color = Color.White.copy(alpha = 0.6f), fontSize = 11.sp)
            Text(if (latency != null) "延迟 %.1f ms".format(latency) else "延迟 --", color = latencyColor, fontSize = 11.sp,
                 fontWeight = FontWeight.SemiBold, fontFamily = FontFamily.Monospace)
        }
        val details = buildList {
            add(if (overUSB) "USB" else "网络")
            stats.rttMs?.let { add("RTT %.1fms".format(it)) }
            stats.encodeMs?.let { add("编码 %.1fms".format(it)) }
            if (stats.bitrateMbps > 0.05) add("%.1fMbps".format(stats.bitrateMbps))
        }
        Text(details.joinToString("  "), color = Color.White.copy(alpha = 0.75f), fontSize = 9.5.sp, fontFamily = FontFamily.Monospace)
    }
}

// MARK: Header, rail and button row

@Composable
private fun Header(connection: MacConnection, actions: ScreenActions, tablet: Boolean) {
    val screen = connection.screen
    Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        LeadingButton(actions, onPicture = false)
        if (tablet) connection.device(screen?.deviceID)?.let { DeviceIcon(it, size = 32.dp, modifier = Modifier.padding(start = 4.dp)) }
        Column(Modifier.weight(1f).padding(horizontal = 6.dp)) {
            Text(screen?.name ?: "设备画面", color = Color.White, style = MaterialTheme.typography.titleMedium,
                 fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(connection.hostName, color = Color.White.copy(alpha = 0.6f), style = MaterialTheme.typography.bodySmall,
                 maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (actions.canAdd) HeaderButton(Icons.Outlined.Add, "添加设备", onClick = actions.addDevices)
        if (actions.showsSeveral) LayoutButton(connection, actions)
        if (actions.isOpen) {
            // A narrow header leaves the screenshot to the More menu when it has the layout and add buttons.
            if (tablet || !actions.showsSeveral) HeaderButton(Icons.Outlined.CameraAlt, "保存设备截图", onClick = actions::screenshot)
            if (actions.showsPictureInPicture) HeaderButton(Icons.Outlined.PictureInPictureAlt, "画中画", onClick = actions.pictureInPicture::enter)
            HeaderButton(Icons.Outlined.Fullscreen, "全屏") { actions.setFullScreen(true) }
        }
    }
}

/** Shrinks the devices into small windows over the device list, like a minimized call. */
@Composable
private fun LeadingButton(actions: ScreenActions, onPicture: Boolean) {
    if (onPicture) {
        Box(Modifier.size(44.dp).clip(CircleShape).clickable(onClickLabel = "缩小为小窗", onClick = actions::minimize),
            contentAlignment = Alignment.Center) {
            Box(Modifier.size(40.dp).background(Color.Black.copy(alpha = 0.45f), CircleShape).border(0.5.dp, Color.White.copy(alpha = 0.12f), CircleShape),
                contentAlignment = Alignment.Center) {
                Icon(Icons.Outlined.KeyboardArrowDown, "缩小为小窗", tint = Color.White)
            }
        }
    } else {
        HeaderButton(Icons.Outlined.KeyboardArrowDown, "缩小为小窗", onClick = actions::minimize)
    }
}

/** One device large with the others in small windows, or the stage in either style. */
@Composable
private fun LayoutButton(connection: MacConnection, actions: ScreenActions) {
    var open by remember { mutableStateOf(false) }
    Box {
        HeaderButton(connection.layoutChoice.icon, "布局：${connection.layoutChoice.title}") { open = true }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            LayoutChoiceItems(connection.layoutChoice) {
                open = false
                actions.chooseLayout(it)
            }
        }
    }
}

@Composable
private fun HeaderButton(icon: ImageVector, label: String, selected: Boolean = false, onClick: () -> Unit) {
    Box(
        Modifier.size(44.dp).clip(CircleShape).clickable(onClickLabel = label, onClick = onClick).semantics { contentDescription = label },
        contentAlignment = Alignment.Center,
    ) {
        Box(
            Modifier.size(36.dp).background(if (selected) PhoneUseColors.mint else Color.White.copy(alpha = 0.1f), CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            Icon(icon, contentDescription = null, tint = if (selected) PhoneUseColors.ink else Color.White, modifier = Modifier.size(20.dp))
        }
    }
}

/** The devices shown at once, above their pictures: tap one to control it, or close it. */
@Composable
private fun DeviceBar(connection: MacConnection) {
    Row(
        Modifier.fillMaxWidth().height(48.dp).horizontalScroll(rememberScrollState()).padding(horizontal = 12.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        DeviceChips(connection)
    }
}

@Composable
private fun DeviceChips(connection: MacConnection) {
    for (item in connection.screens) {
        val focused = item.deviceID == connection.screen?.deviceID
        val content = if (focused) PhoneUseColors.ink else Color.White
        Row(
            Modifier.height(34.dp).clip(CircleShape).background(if (focused) PhoneUseColors.mint else Color.White.copy(alpha = 0.12f))
                .semantics { stateDescription = if (focused) "正在操控" else "" },
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Row(
                Modifier.fillMaxHeight().clickable(onClickLabel = "操控这台设备") { connection.focus(item.deviceID) }.padding(start = 12.dp, end = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                if (connection.audioDeviceID == item.deviceID) Icon(Icons.AutoMirrored.Outlined.VolumeUp, null, tint = content, modifier = Modifier.size(12.dp))
                Text(item.name, color = content, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
            }
            Box(
                Modifier.fillMaxHeight().width(30.dp).clickable(onClickLabel = "关闭${item.name}的画面") { connection.stopShowing(item.deviceID) },
                contentAlignment = Alignment.Center,
            ) {
                Icon(Icons.Outlined.Close, "关闭${item.name}的画面", tint = content, modifier = Modifier.size(12.dp))
            }
        }
    }
}

/** The controls beside a turned phone's picture: icons alone. */
@Composable
private fun SideBar(connection: MacConnection, actions: ScreenActions) {
    Column(
        Modifier.fillMaxHeight().padding(6.dp).width(52.dp).background(Color.White.copy(alpha = 0.09f), RoundedCornerShape(24.dp))
            .padding(4.dp).verticalScroll(rememberScrollState()),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        LeadingButton(actions, onPicture = false)
        if (actions.canAdd) HeaderButton(Icons.Outlined.Add, "添加设备", onClick = actions.addDevices)
        if (actions.showsSeveral) LayoutButton(connection, actions)
        if (actions.isOpen) {
            if (actions.showsPictureInPicture) HeaderButton(Icons.Outlined.PictureInPictureAlt, "画中画", onClick = actions.pictureInPicture::enter)
            HeaderButton(Icons.Outlined.Fullscreen, "全屏") { actions.setFullScreen(true) }
            Controls(connection, actions, compact = true)
        }
    }
}

/** The buttons under the picture. */
@Composable
private fun ControlRow(connection: MacConnection, actions: ScreenActions) {
    Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
        Row(
            Modifier.padding(horizontal = 12.dp, vertical = 6.dp).widthIn(max = 480.dp).fillMaxWidth()
                .background(Color.White.copy(alpha = 0.09f), RoundedCornerShape(24.dp)).padding(5.dp),
            horizontalArrangement = Arrangement.SpaceEvenly,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Controls(connection, actions, compact = false)
        }
    }
}

@Composable
private fun Controls(connection: MacConnection, actions: ScreenActions, compact: Boolean) {
    val buttons = actions.buttons
    for (button in navigationButtons) {
        if (button.name in buttons) ControlButton(button.icon, button.title, compact) { actions.press(button.name) }
    }
    if (!compact) {
        ControlButton(if (actions.keyboard) Icons.Outlined.KeyboardHide else Icons.Outlined.Keyboard,
                      if (actions.keyboard) "收起" else "键盘", compact, selected = actions.keyboard, onClick = actions::toggleKeyboard)
        var clipboard by remember { mutableStateOf(false) }
        Box {
            ControlButton(Icons.Outlined.ContentPaste, "剪贴板", compact) { clipboard = true }
            DropdownMenu(expanded = clipboard, onDismissRequest = { clipboard = false }) {
                ClipboardItems(connection, actions) { clipboard = false }
            }
        }
        if (actions.canPlaySound) {
            ControlButton(if (actions.soundPlaying) Icons.AutoMirrored.Outlined.VolumeUp else Icons.AutoMirrored.Outlined.VolumeOff,
                          if (actions.soundPlaying) "静音" else "声音", compact, selected = actions.soundPlaying, onClick = connection::toggleAudio)
        }
    } else {
        // Always reachable when the landscape keyboard shortens the rail.
        ControlButton(if (actions.keyboard) Icons.Outlined.KeyboardHide else Icons.Outlined.Keyboard,
                      if (actions.keyboard) "收起键盘" else "显示键盘", compact, selected = actions.keyboard, onClick = actions::toggleKeyboard)
    }
    var more by remember { mutableStateOf(false) }
    Box {
        ControlButton(Icons.Outlined.MoreHoriz, "更多", compact) { more = true }
        DropdownMenu(expanded = more, onDismissRequest = { more = false }) {
            val done = { more = false }
            if (compact || actions.showsSeveral) {
                MenuItem("保存设备截图", Icons.Outlined.CameraAlt) { done(); actions.screenshot() }
            }
            RecordingItem(connection, actions, done)
            if (compact && actions.canPlaySound) {
                MenuItem(if (actions.soundPlaying) "关闭声音" else "播放设备声音",
                         if (actions.soundPlaying) Icons.AutoMirrored.Outlined.VolumeOff else Icons.AutoMirrored.Outlined.VolumeUp) {
                    done(); connection.toggleAudio()
                }
            }
            if (compact) ClipboardItems(connection, actions, done)
            if (actions.capabilities?.canRotate == true) {
                HorizontalDivider()
                RotateItems(connection, done)
            }
            MoreItems(connection, actions, done)
            if (!actions.showsSeveral) {
                HorizontalDivider()
                MenuItem("关闭设备画面", Icons.Outlined.Close) { done(); actions.close() }
            }
        }
    }
}

@Composable
private fun RecordingItem(connection: MacConnection, actions: ScreenActions, done: () -> Unit) {
    if (connection.isRecording) {
        MenuItem("停止录屏", Icons.Outlined.Stop) { done(); connection.stopRecording() }
    } else {
        MenuItem(if (actions.showsSeveral) "录制全部设备（同框）" else "录制屏幕", Icons.Outlined.FiberManualRecord) {
            done(); connection.startRecording()
        }
    }
}

/** Text between this phone and the device: paste into its focused field, or copy what it copied. */
@Composable
private fun ClipboardItems(connection: MacConnection, actions: ScreenActions, done: () -> Unit) {
    MenuItem("粘贴到设备", Icons.Outlined.ContentPaste) {
        done()
        actions.setKeyboard(false)
        connection.pasteToDevice()
    }
    MenuItem("从设备复制", Icons.Outlined.ContentCopy) { done(); connection.copyFromDevice() }
}

@Composable
private fun RotateItems(connection: MacConnection, done: () -> Unit) {
    MenuItem("向左旋转", Icons.AutoMirrored.Outlined.RotateLeft) { done(); connection.send(ClientMessage.Rotate(RemoteRotation.LEFT)) }
    MenuItem("向右旋转", Icons.AutoMirrored.Outlined.RotateRight) { done(); connection.send(ClientMessage.Rotate(RemoteRotation.RIGHT)) }
}

/** Volume, lock, the devices shown at once and the streaming figures, which the button row has no room for. */
@Composable
private fun MoreItems(connection: MacConnection, actions: ScreenActions, done: () -> Unit) {
    val screen = actions.screen
    if (actions.canAdd || actions.showsSeveral) {
        HorizontalDivider()
        if (actions.canAdd) MenuItem("添加设备…", Icons.Outlined.LibraryAdd) { done(); actions.addDevices() }
        if (actions.showsSeveral && screen != null) {
            MenuItem("关闭“${screen.name}”的画面", Icons.Outlined.Close) { done(); connection.stopShowing(screen.deviceID) }
            MenuItem("关闭全部设备画面", Icons.Outlined.ViewAgenda) { done(); actions.closeAll() }
        }
    }
    val hardware = hardwareButtons.filter { it.name in actions.buttons }
    if (hardware.isNotEmpty()) {
        HorizontalDivider()
        for (button in hardware) MenuItem(button.title, button.icon) { done(); actions.press(button.name) }
    }
    HorizontalDivider()
    DropdownMenuItem(
        text = { Text("显示传输统计") },
        leadingIcon = { Icon(Icons.Outlined.BarChart, null) },
        trailingIcon = { if (connection.showsStatistics) Icon(Icons.Outlined.Check, null) },
        onClick = { done(); connection.showsStatistics = !connection.showsStatistics },
    )
}

@Composable
private fun ControlButton(icon: ImageVector, title: String, compact: Boolean, selected: Boolean = false, onClick: () -> Unit) {
    val tint = if (selected) PhoneUseColors.ink else Color.White
    Column(
        Modifier.widthIn(min = if (compact) 44.dp else 52.dp).heightIn(min = 44.dp).clip(RoundedCornerShape(18.dp))
            .background(if (selected) PhoneUseColors.mint else Color.Transparent)
            .clickable(onClickLabel = title, onClick = onClick).padding(horizontal = 6.dp, vertical = 4.dp)
            .semantics { contentDescription = title },
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(22.dp))
        if (!compact) {
            Spacer(Modifier.height(4.dp))
            Text(title, color = tint, fontSize = 11.sp, fontWeight = FontWeight.Medium, maxLines = 1)
        }
    }
}

@Composable
private fun MenuItem(title: String, icon: ImageVector, onClick: () -> Unit) {
    DropdownMenuItem(text = { Text(title) }, leadingIcon = { Icon(icon, null) }, onClick = onClick)
}

// MARK: Floating ball menu

/**
 * Full rows where possible: three by three like AssistiveTouch for an iPhone's buttons, four across
 * for Android's extra keys, and two rows in landscape.
 */
private fun menuColumns(actions: ScreenActions, wide: Boolean): Int {
    val optional = listOf(actions.canPlaySound, actions.showsPictureInPicture, actions.capabilities?.canRotate == true)
    // Keyboard, clipboard, screenshot, recording, more and exit are always there.
    val count = navigationButtons.count { it.name in actions.buttons } + 6 + optional.count { it }
    if (wide) return ((count + 1) / 2).coerceIn(3, 6)
    return if (count <= 9) 3 else 4
}

/** The focused device's actions, opened from the floating ball. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun MenuPanel(connection: MacConnection, actions: ScreenActions, columns: Int) {
    val tile = 66.dp
    val spacing = 8.dp
    Column(
        // Two spare points, as each tile's width rounds to whole pixels and one too few drops a column.
        Modifier.width(tile * columns + spacing * (columns - 1) + 34.dp)
            .background(Color(0xF01C1F20), RoundedCornerShape(27.dp)).border(0.5.dp, Color.White.copy(alpha = 0.12f), RoundedCornerShape(27.dp))
            .clickable(interactionSource = remember { MutableInteractionSource() }, indication = null) {}
            .verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Column {
            Text(actions.screen?.name ?: "设备画面", color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 17.sp, maxLines = 1,
                 overflow = TextOverflow.Ellipsis)
            Text(connection.hostName, color = Color.White.copy(alpha = 0.6f), fontSize = 12.sp, maxLines = 1)
        }
        WorkspaceActions(connection, actions)
        if (connection.isGridStage) {
            Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) { DeviceChips(connection) }
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(spacing), verticalArrangement = Arrangement.spacedBy(12.dp), maxItemsInEachRow = columns) {
            MenuTiles(connection, actions)
        }
    }
}

/** Where the devices are and which: shrink them into small windows, change the layout, add more. */
@Composable
private fun WorkspaceActions(connection: MacConnection, actions: ScreenActions) {
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        BallAction("小窗", Icons.Outlined.KeyboardArrowDown, "缩小为小窗", Modifier.weight(1f), onClick = actions::minimize)
        if (actions.showsSeveral) {
            var open by remember { mutableStateOf(false) }
            Box(Modifier.weight(1f)) {
                BallAction("布局", connection.layoutChoice.icon, "布局：${connection.layoutChoice.title}", Modifier.fillMaxWidth()) { open = true }
                DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
                    LayoutChoiceItems(connection.layoutChoice) {
                        open = false
                        actions.chooseLayout(it)
                    }
                }
            }
        }
        if (actions.canAdd) BallAction("添加", Icons.Outlined.Add, "添加设备", Modifier.weight(1f), onClick = actions.addDevices)
    }
}

@Composable
private fun BallAction(title: String, icon: ImageVector, label: String, modifier: Modifier = Modifier, onClick: () -> Unit) {
    Row(
        modifier.heightIn(min = 44.dp).clip(CircleShape).clickable(onClickLabel = label, onClick = onClick)
            .semantics { contentDescription = label },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.Center,
    ) {
        Row(
            Modifier.fillMaxWidth().height(38.dp).background(Color.White.copy(alpha = 0.12f), CircleShape).padding(horizontal = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp, Alignment.CenterHorizontally),
        ) {
            Icon(icon, null, tint = Color.White, modifier = Modifier.size(15.dp))
            Text(title, color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
        }
    }
}

@Composable
private fun MenuTiles(connection: MacConnection, actions: ScreenActions) {
    val closing = { action: () -> Unit -> { actions.closeMenu(); action() } }
    for (button in navigationButtons) {
        if (button.name in actions.buttons) MenuTile(button.title, button.icon, onClick = closing { actions.press(button.name) })
    }
    MenuTile("键盘", Icons.Outlined.Keyboard, label = "显示键盘", onClick = closing {
        val capabilities = actions.capabilities
        if (capabilities != null && !capabilities.keyboard) connection.notify(capabilities.keyboardUnavailableReason ?: "这台设备不支持键盘输入")
        else actions.setKeyboard(true)
    })
    var clipboard by remember { mutableStateOf(false) }
    Box {
        MenuTile("剪贴板", Icons.Outlined.ContentPaste) { clipboard = true }
        DropdownMenu(expanded = clipboard, onDismissRequest = { clipboard = false }) {
            ClipboardItems(connection, actions) { clipboard = false; actions.closeMenu() }
        }
    }
    if (actions.canPlaySound) {
        MenuTile(if (actions.soundPlaying) "静音" else "声音",
                 if (actions.soundPlaying) Icons.AutoMirrored.Outlined.VolumeUp else Icons.AutoMirrored.Outlined.VolumeOff,
                 label = if (actions.soundPlaying) "关闭设备声音" else "播放设备声音", selected = actions.soundPlaying,
                 onClick = closing(connection::toggleAudio))
    }
    MenuTile("截图", Icons.Outlined.CameraAlt, label = "保存设备截图", onClick = closing(actions::screenshot))
    if (connection.isRecording) {
        MenuTile("停止录屏", Icons.Outlined.Stop, tint = Color(0xFFE5484D), onClick = closing(connection::stopRecording))
    } else {
        MenuTile(if (actions.showsSeveral) "同框录制" else "录屏", Icons.Outlined.FiberManualRecord,
                 label = if (actions.showsSeveral) "录制全部设备（同框）" else "录制屏幕", onClick = closing(connection::startRecording))
    }
    if (actions.showsPictureInPicture) {
        MenuTile("画中画", Icons.Outlined.PictureInPictureAlt, label = "在其他 App 上方显示设备画面", onClick = closing {
            actions.setKeyboard(false)
            actions.pictureInPicture.enter()
        })
    }
    if (actions.capabilities?.canRotate == true) {
        var rotate by remember { mutableStateOf(false) }
        Box {
            MenuTile("旋转", Icons.Outlined.ScreenRotation) { rotate = true }
            DropdownMenu(expanded = rotate, onDismissRequest = { rotate = false }) {
                RotateItems(connection) { rotate = false; actions.closeMenu() }
            }
        }
    }
    var more by remember { mutableStateOf(false) }
    Box {
        MenuTile("更多", Icons.Outlined.MoreHoriz, label = "更多设备操作") { more = true }
        DropdownMenu(expanded = more, onDismissRequest = { more = false }) {
            val done = { more = false; actions.closeMenu() }
            MoreItems(connection, actions, done)
            HorizontalDivider()
            // Closing loses nothing and the device can be reopened, so it is not destructive.
            MenuItem("关闭设备画面", Icons.Outlined.Close) { done(); actions.close() }
        }
    }
    MenuTile("退出全屏", Icons.Outlined.FullscreenExit, label = "回到顶部和底部都有按钮的布局") { actions.setFullScreen(false) }
}

@Composable
private fun MenuTile(title: String, icon: ImageVector, label: String = title, selected: Boolean = false, tint: Color? = null,
                     onClick: () -> Unit) {
    Column(
        Modifier.width(66.dp).clip(RoundedCornerShape(12.dp)).clickable(onClickLabel = label, onClick = onClick)
            .semantics { contentDescription = label },
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Box(
            Modifier.size(50.dp).background(tint ?: if (selected) PhoneUseColors.mint else Color.White.copy(alpha = 0.12f), CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            Icon(icon, null, tint = if (selected) PhoneUseColors.ink else Color.White, modifier = Modifier.size(22.dp))
        }
        Text(title, color = Color.White.copy(alpha = 0.9f), fontSize = 11.sp, fontWeight = FontWeight.Medium, maxLines = 1)
    }
}
