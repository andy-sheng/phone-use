package cn.andysheng.phoneuse.mobile.connection

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.SystemClock
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.unit.IntSize
import androidx.core.content.edit
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.data.HostStore
import cn.andysheng.phoneuse.mobile.media.CompositeRecorder
import cn.andysheng.phoneuse.mobile.media.MediaRouter
import cn.andysheng.phoneuse.mobile.media.MovieRecorder
import cn.andysheng.phoneuse.mobile.media.RecordingResult
import cn.andysheng.phoneuse.mobile.media.ScreenRecorder
import cn.andysheng.phoneuse.mobile.media.ScreenshotSaver
import cn.andysheng.phoneuse.mobile.media.VideoSaver
import cn.andysheng.phoneuse.mobile.media.VideoSink
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.remote.ClientMessage
import cn.andysheng.phoneuse.remote.REMOTE_CLIPBOARD_LIMIT
import cn.andysheng.phoneuse.remote.REMOTE_MAXIMUM_SHOWN_DEVICES
import cn.andysheng.phoneuse.remote.REMOTE_TEXT_LIMIT
import cn.andysheng.phoneuse.remote.RemoteDevice
import cn.andysheng.phoneuse.remote.RemoteDeviceCapabilities
import cn.andysheng.phoneuse.remote.RemoteError
import cn.andysheng.phoneuse.remote.RemoteFeature
import cn.andysheng.phoneuse.remote.RemoteHost
import cn.andysheng.phoneuse.remote.RemoteMacKind
import cn.andysheng.phoneuse.remote.RemoteOccupant
import cn.andysheng.phoneuse.remote.RemotePlatform
import cn.andysheng.phoneuse.remote.RemoteSession
import cn.andysheng.phoneuse.remote.ServerMessage
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * One session with a paired Mac: its devices and the devices this phone shows, one or any number at
 * once, as `MacConnection` on the iPhone. State is Compose state, changed on the main thread.
 */
class MacConnection(val host: RemoteHost, private val store: HostStore, context: Context) {
    sealed class State {
        data object Connecting : State()
        data object Connected : State()
        data class Failed(val message: String) : State()
    }

    /** Where the shown devices are, like a video call's speaker view, gallery and minimized call. */
    enum class Layout {
        /** The focused device fills the screen; the others float in a stack of small windows over it. */
        FOCUSED,
        /** The stage: every shown device on screen together, arranged by `stageStyle`. */
        STAGE,
        /**
         * None fills the screen. They float in a stack of small windows over the device list, which
         * stays usable, such as to start or open more devices.
         */
        WINDOWS,
    }

    /** How the stage arranges the devices, like a video call's speaker and gallery views. */
    enum class StageStyle {
        /** The focused device large, the others in a strip of previews beside or below it. */
        PRIMARY,
        /** Every device the same size, side by side. */
        GRID,
    }

    /** A shown device. */
    data class Screen(
        val deviceID: String,
        val name: String,
        val platform: RemotePlatform,
        val capabilities: RemoteDeviceCapabilities? = null,
        /** Set when the Mac stops showing the device; the view offers to open it again. */
        val closedReason: String? = null,
        /** Tags the device's packets while the Mac shows devices with `show`. */
        val stream: Int? = null,
        /** The picture's size as the Mac opened it, before the first key frame tells. */
        val width: Int = 0,
        val height: Int = 0,
    ) {
        val isOpening: Boolean get() = capabilities == null && closedReason == null
        val isOpen: Boolean get() = capabilities != null && closedReason == null
    }

    private val context = context.applicationContext
    private val preferences = context.getSharedPreferences("phoneuse", Context.MODE_PRIVATE)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val router = MediaRouter()
    private var recorder: MovieRecorder? = null
    private var session: RemoteSession? = null
    private var events: Job? = null
    private var noticeJob: Job? = null
    private var keyFrameJob: Job? = null
    private var statsJob: Job? = null
    /** The devices the Mac was last told this phone draws small. */
    private var sentThumbnails: List<String>? = null
    /** While devices change together, the Mac hears which are small once, in the right order. */
    private var holdsThumbnails = false
    /** Started devices that the Mac reported ready before its device list had them. */
    private val pendingReady = HashSet<String>()
    private var refusedControlAt = 0L

    var state by mutableStateOf<State>(State.Connecting)
        private set
    var hostName by mutableStateOf(host.hostName)
        private set
    var macKind by mutableStateOf<RemoteMacKind?>(host.macKind)
        private set
    var devices by mutableStateOf(emptyList<RemoteDevice>())
        private set
    var hasDeviceList by mutableStateOf(false)
        private set
    /** Whether the session runs over a USB cable. */
    var overUSB by mutableStateOf(false)
        private set

    private var shownScreens by mutableStateOf(emptyList<Screen>())
    /** Shown devices, in order. */
    var screens: List<Screen>
        get() = shownScreens
        private set(value) {
            shownScreens = value
            updateThumbnails()
        }

    private var focused by mutableStateOf<String?>(null)
    /** The shown device that input goes to, and the large one on the stage. */
    var focusedID: String?
        get() = focused
        private set(value) {
            val old = focused
            focused = value
            // Choosing a preview swaps it with the large device, which takes the preview's place.
            if (layout == Layout.STAGE && stageStyle == StageStyle.PRIMARY && old != null && value != null && old != value) {
                val slots = previewSlots.toMutableList()
                val from = slots.indexOf(old)
                val to = slots.indexOf(value)
                if (from >= 0 && to >= 0) {
                    slots[from] = value
                    slots[to] = old
                    previewSlots = slots
                }
            }
            updateThumbnails()
        }

    private var currentLayout by mutableStateOf(Layout.FOCUSED)
    var layout: Layout
        get() = currentLayout
        private set(value) {
            currentLayout = value
            updateThumbnails()
        }

    private var currentStageStyle by mutableStateOf(
        if (preferences.getString(STAGE_STYLE, null) == StageStyle.PRIMARY.name) StageStyle.PRIMARY else StageStyle.GRID)
    /** The stage's arrangement, remembered for the next stage. */
    var stageStyle: StageStyle
        get() = currentStageStyle
        private set(value) {
            currentStageStyle = value
            updateThumbnails()
        }

    /** Every shown device in the order of the stage's preview strip; the large one's place is where it goes back to. */
    var previewSlots by mutableStateOf(emptyList<String>())
        private set
    /** The upright size of each shown device's picture once one has arrived, wherever it is drawn. */
    var videoSizes by mutableStateOf(emptyMap<String, IntSize>())
        private set
    /** The stack of small windows: its order and where it rests. */
    val deck = FloatingDeckState()
    /** Whether the devices can shrink into small windows over the device list. */
    var allowsWindows = true

    /** `RemoteFeature` values the Mac offers on this connection. */
    var features by mutableStateOf(emptySet<String>())
        private set
    /** The device whose sound this phone plays, and whether the Mac has started sending it. */
    var audioDeviceID by mutableStateOf<String?>(null)
        private set
    var audioPlaying by mutableStateOf(false)
        private set
    var notice by mutableStateOf<String?>(null)
        private set
    /** Devices this phone asked the Mac to start, until the Mac answers. */
    var starting by mutableStateOf(emptySet<String>())
        private set
    /** The device opened last from this phone, offered to continue with. */
    var lastDeviceID by mutableStateOf(preferences.getString(lastDeviceKey(), null))
        private set

    private var recordingStart by mutableStateOf<Long?>(null)
    /** When the current screen recording began, in `SystemClock.elapsedRealtime` milliseconds. */
    var recordingStartedAt: Long?
        get() = recordingStart
        private set(value) {
            recordingStart = value
            updateThumbnails()
        }

    /** A simulator started from this phone that is now ready; the device list opens it. */
    var readyToOpen by mutableStateOf<RemoteDevice?>(null)
    /** The focused device's streaming figures, measured while `showsStatistics` is on. */
    val stats = StreamStats()
    var showsStatistics: Boolean
        get() = statisticsShown
        set(value) {
            statisticsShown = value
            preferences.edit { putBoolean(SHOWS_STATISTICS, value) }
            updateStatistics()
        }
    private var statisticsShown by mutableStateOf(preferences.getBoolean(SHOWS_STATISTICS, false))

    private fun lastDeviceKey() = "lastDevice.${host.hostID}"

    /** The focused device, which a single-device view shows. */
    val screen: Screen? get() = screens.firstOrNull { it.deviceID == focusedID } ?: screens.firstOrNull()
    val isShowing: Boolean get() = screens.isNotEmpty()
    val showsSeveral: Boolean get() = screens.size > 1
    /** Whether a device, or the stage, fills the screen. */
    val isExpanded: Boolean get() = isShowing && layout != Layout.WINDOWS
    /** Whether the screen shows every shown device together. */
    val isStaged: Boolean get() = layout == Layout.STAGE && showsSeveral
    val isPrimaryStage: Boolean get() = isStaged && stageStyle == StageStyle.PRIMARY
    val isGridStage: Boolean get() = isStaged && stageStyle == StageStyle.GRID
    /** What fills the screen, as the layout menus name it. */
    val layoutChoice: LayoutChoice
        get() = when {
            !isStaged -> LayoutChoice.FOCUSED
            stageStyle == StageStyle.PRIMARY -> LayoutChoice.PRIMARY
            else -> LayoutChoice.GRID
        }
    /** Shown devices floating in the stack of small windows, the one in front first. */
    val windowed: List<Screen>
        get() {
            val members = when (layout) {
                Layout.WINDOWS -> screens
                Layout.FOCUSED -> screens.filter { it.deviceID != screen?.deviceID }
                Layout.STAGE -> emptyList()
            }
            return members.sortedBy { deck.rank(it.deviceID) }
        }
    /** The devices in the stage's preview strip, beside the large one. */
    val stagePreviews: List<Screen>
        get() = previewSlots.mapNotNull { id -> if (id == screen?.deviceID) null else screens.firstOrNull { it.deviceID == id } }
    /** The devices drawn small, in the order shown. A recording keeps every device at full size. */
    private val thumbnailIDs: List<String>
        get() {
            if (isRecording) return emptyList()
            val all = screens.map { it.deviceID }
            return when (layout) {
                Layout.WINDOWS -> all
                Layout.FOCUSED -> all.filter { it != screen?.deviceID }
                Layout.STAGE -> if (isPrimaryStage) all.filter { it != screen?.deviceID } else emptyList()
            }
        }
    /** Whether the Mac can show several devices at once; older Macs cannot. */
    val canShowSeveral: Boolean get() = RemoteFeature.MULTIVIEW in features
    val canPlayAudio: Boolean get() = RemoteFeature.AUDIO in features

    /** The last opened device, while it is ready and not on screen. */
    val continuableDevice: RemoteDevice?
        get() = lastDeviceID?.takeIf { screens.isEmpty() }?.let { id -> devices.firstOrNull { it.id == id && it.isReady } }

    fun device(id: String?): RemoteDevice? = id?.let { devices.firstOrNull { device -> device.id == it } }
    /** The AI agent operating a device on the Mac, from the latest device list. */
    fun occupant(deviceID: String?): RemoteOccupant? = device(deviceID)?.occupant
    /** Whether the Mac says the device's display is off; its last picture is out of date then. */
    fun isDisplayOff(deviceID: String): Boolean = device(deviceID)?.screenOff == true
    /** Whether the Mac says the device's lock screen is up. */
    fun isLocked(deviceID: String): Boolean = device(deviceID)?.locked == true
    /** Whether a shown device is this very phone, which can be watched but not controlled from here. */
    fun isThisDevice(deviceID: String?): Boolean = device(deviceID)?.let(ThisDevice::isThis) == true

    /** Tells the Mac which devices are drawn small, so their video is small and the large device keeps the link. */
    private fun updateThumbnails() {
        if (holdsThumbnails) return
        val session = session ?: return
        if (RemoteFeature.THUMBNAILS !in features || !canShowSeveral) return
        val ids = thumbnailIDs
        if (ids == sentThumbnails) return
        sentThumbnails = ids
        session.post(ClientMessage.Thumbnails(ids))
    }

    // MARK: Connection

    fun connectIfNeeded() {
        if (events == null) connect()
    }

    /** The Mac sends the current list on every subscription, even when it hasn't changed. */
    fun refreshDevices() {
        if (state is State.Failed) return connect()
        if (state == State.Connected) session?.post(ClientMessage.SubscribeDevices)
    }

    fun connect() {
        events?.cancel()
        session?.close()
        session = null
        router.stopAll()
        state = State.Connecting
        hasDeviceList = false
        // The Mac answers a start only on the connection that asked for it.
        starting = emptySet()
        pendingReady.clear()
        events = scope.launch {
            val session = try {
                store.connect(host)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                lost(RemoteError.from(e).message ?: string(R.string.cannot_connect))
                return@launch
            }
            attach(session)
            try {
                for (event in session.events) handle(event)
                lost(string(R.string.connection_lost, session.hostName))
            } catch (e: CancellationException) {
                session.close()
                throw e
            } catch (e: Throwable) {
                val error = RemoteError.from(e)
                lost(if (error is RemoteError.Closed || error is RemoteError.TimedOut) string(R.string.connection_lost, session.hostName)
                     else error.message ?: string(R.string.disconnected))
            }
        }
    }

    private fun attach(session: RemoteSession) {
        session.videoHandler = router::deliver
        session.audioHandler = router::deliver
        this.session = session
        features = session.features
        hostName = session.hostName
        macKind = session.host.macKind
        state = State.Connected
        session.post(ClientMessage.SubscribeDevices)
        // Before the devices open again, so they start at their sizes.
        sentThumbnails = null
        updateThumbnails()
        if (screens.isNotEmpty()) {
            // A Mac that no longer shows several devices keeps the focused one.
            if (!canShowSeveral && screens.size > 1) screen?.let { screens = listOf(it) }
            if (layout == Layout.STAGE && screens.size < 2) layout = Layout.FOCUSED
            reopen()
        }
    }

    /** A connection attempt or session that ended. The Mac's fatal error says more than what follows it. */
    private fun lost(message: String) {
        if (state !is State.Failed) state = State.Failed(message)
        session?.close()
        session = null
        router.stopAll()
        updateStatistics()
    }

    fun disconnect() {
        stopRecording()
        stopAudio(notify = false)
        events?.cancel()
        events = null
        noticeJob?.cancel()
        notice = null
        starting = emptySet()
        pendingReady.clear()
        router.stopAll()
        session?.close()
        session = null
        updateStatistics()
    }

    /** Ends everything for good, such as when the Mac's page goes away. */
    fun dispose() {
        disconnect()
        router.player.stop()
        scope.cancel()
    }

    /**
     * Reconnects after the app returns to the foreground when the system dropped the connection,
     * or refreshes the picture when the session stayed open.
     */
    fun resume() {
        when {
            state is State.Failed -> connect()
            state == State.Connected && screen?.capabilities != null -> requestKeyFrame()
        }
    }

    // MARK: Showing devices

    /** Brings a device up to fill the screen. Devices shown already go on in small windows; an older Mac replaces the one shown. */
    fun open(device: RemoteDevice) {
        show(if (canShowSeveral) screens.map { it.deviceID } + device.id else listOf(device.id), device.id, Layout.FOCUSED)
    }

    /** Adds a device to the stack of small windows over the device list, which stays in front. */
    fun addToWindows(device: RemoteDevice) {
        if (!canShowSeveral || !allowsWindows || layout != Layout.WINDOWS) return open(device)
        show(screens.map { it.deviceID } + device.id)
    }

    /** Shows these devices together on the stage, with any shown already, in the stage's last style. */
    fun showOnStage(deviceIDs: List<String>) {
        show(screens.map { it.deviceID } + deviceIDs, screen?.deviceID ?: deviceIDs.firstOrNull(), Layout.STAGE)
    }

    /** Shows these devices too, after those already shown, keeping the layout. */
    fun add(deviceIDs: List<String>) = show(screens.map { it.deviceID } + deviceIDs)

    /** Brings one shown device up to fill the screen, the others in the stack of small windows. */
    fun expand(deviceID: String) {
        if (screens.none { it.deviceID == deviceID }) return
        noteFocusMove(deviceID, Layout.FOCUSED)
        focus(deviceID)
        layout = Layout.FOCUSED
    }

    /** Puts every shown device in the stack of small windows, to use the rest of the app. The device in front stays on top. */
    fun minimize() {
        if (!isShowing || !allowsWindows) return
        screen?.deviceID?.let(deck::bringToFront)
        deck.placement = deck.placement.copy(stashed = false)
        layout = Layout.WINDOWS
    }

    /** Fills the screen with the focused device or the stage in either style. `primaryID` comes up as the large device. */
    fun setLayout(choice: LayoutChoice, primaryID: String? = null) {
        if (!isShowing) return
        if (primaryID != null && screens.any { it.deviceID == primaryID }) {
            noteFocusMove(primaryID, if (choice == LayoutChoice.FOCUSED) Layout.FOCUSED else Layout.STAGE)
            focus(primaryID)
        }
        when (choice) {
            LayoutChoice.FOCUSED -> layout = Layout.FOCUSED
            LayoutChoice.PRIMARY, LayoutChoice.GRID -> {
                if (!showsSeveral) {
                    layout = Layout.FOCUSED
                    return
                }
                val style = if (choice == LayoutChoice.PRIMARY) StageStyle.PRIMARY else StageStyle.GRID
                if (stageStyle != style) {
                    stageStyle = style
                    preferences.edit { putString(STAGE_STYLE, style.name) }
                }
                layout = Layout.STAGE
            }
        }
    }

    /** Enters the stage in its last style, or brings the focused device back up alone. */
    fun toggleStage() = setLayout(
        when {
            isStaged -> LayoutChoice.FOCUSED
            stageStyle == StageStyle.PRIMARY -> LayoutChoice.PRIMARY
            else -> LayoutChoice.GRID
        })

    /** Switches the stage between its two styles, entering it if needed. */
    fun toggleStageStyle() = setLayout(
        when {
            isPrimaryStage -> LayoutChoice.GRID
            isGridStage -> LayoutChoice.PRIMARY
            stageStyle == StageStyle.PRIMARY -> LayoutChoice.GRID
            else -> LayoutChoice.PRIMARY
        })

    /** Brings a small window to the top of the stack, without controlling its device. */
    fun bringToFront(deviceID: String) = deck.bringToFront(deviceID)

    /** Coming up from the stack over another large device, that device takes the top of the stack, to tap back to. */
    private fun noteFocusMove(deviceID: String, target: Layout) {
        val current = screen?.deviceID ?: return
        if (layout == Layout.FOCUSED && target == Layout.FOCUSED && current != deviceID) deck.bringToFront(current)
    }

    /**
     * Shows these devices at once, or the first alone when the Mac cannot show several. Devices
     * already shown go on without opening again; new ones join the top of the stack of small
     * windows and the end of the stage's previews. `focus` and `targetLayout` change with them.
     */
    fun show(deviceIDs: List<String>, focus: String? = null, targetLayout: Layout? = null) {
        val ids = deviceIDs.distinct().take(if (canShowSeveral) REMOTE_MAXIMUM_SHOWN_DEVICES else 1)
        if (ids.isEmpty()) return closeScreen()
        val previous = screens
        val previousIDs = previous.map { it.deviceID }
        val previousFocus = screen?.deviceID
        // On the stage with previews, the first preview comes up when the large device goes.
        val successors = if (isPrimaryStage) previewSlots.filter { it != previousFocus } else previousIDs
        holdsThumbnails = true
        if (isRecording && ids.toSet() != previousIDs.toSet()) stopRecording(string(R.string.recording_ended_devices_changed))
        for (shown in previous) {
            if (shown.deviceID in ids) continue
            router.stop(shown.deviceID)
            if (audioDeviceID == shown.deviceID) stopAudio(notify = false)
        }
        deck.sync(ids)
        previewSlots = previewSlots.filter { it in ids } + ids.filter { it !in previewSlots }
        screens = ids.map { id ->
            previous.firstOrNull { it.deviceID == id } ?: device(id).let {
                Screen(id, it?.name ?: id, it?.platform ?: RemotePlatform.IOS)
            }
        }
        var newLayout = targetLayout ?: layout
        if (newLayout == Layout.WINDOWS && !allowsWindows) newLayout = Layout.FOCUSED
        if (newLayout == Layout.STAGE && ids.size < 2) newLayout = Layout.FOCUSED
        if (focus != null && focus in ids) {
            noteFocusMove(focus, newLayout)
            focusedID = focus
        } else if (focusedID !in ids) {
            focusedID = previousFocus?.let { successor(it, successors, ids) } ?: ids.first()
        }
        layout = newLayout
        if (videoSizes.keys.any { it !in ids }) videoSizes = videoSizes.filterKeys { it in ids }
        remember(focusedID)
        holdsThumbnails = false
        updateStatistics()
        val session = session ?: return
        if (!canShowSeveral) {
            session.post(ClientMessage.Open(ids[0]))
            return
        }
        // New devices start at their final size; a large device that leaves frees the link first.
        val adds = !previousIDs.containsAll(ids)
        if (adds) updateThumbnails()
        session.post(ClientMessage.Show(ids))
        focusedID?.let { session.post(ClientMessage.Focus(it)) }
        if (!adds) updateThumbnails()
    }

    /** The device to control once `deviceID` goes: the next one along `order`, or else the one before. */
    private fun successor(deviceID: String, order: List<String>, remaining: List<String>): String? {
        val index = order.indexOf(deviceID)
        if (index < 0) return order.firstOrNull { it in remaining }
        return order.drop(index + 1).firstOrNull { it in remaining } ?: order.take(index).lastOrNull { it in remaining }
    }

    /**
     * Stops showing one of several devices. Closing the device that fills the screen returns to the
     * device list with the others in their windows; on the stage the next device comes up.
     */
    fun stopShowing(deviceID: String) {
        val rest = screens.map { it.deviceID }.filter { it != deviceID }
        if (layout == Layout.FOCUSED && deviceID == screen?.deviceID && rest.isNotEmpty() && allowsWindows) {
            show(rest, targetLayout = Layout.WINDOWS)
        } else {
            show(rest)
        }
    }

    /** Sends input to `deviceID`, one of the shown devices. */
    fun focus(deviceID: String) {
        if (focusedID == deviceID || screens.none { it.deviceID == deviceID }) return
        focusedID = deviceID
        remember(deviceID)
        session?.post(ClientMessage.Focus(deviceID))
        updateStatistics()
    }

    private fun remember(deviceID: String?) {
        if (deviceID == null || lastDeviceID == deviceID) return
        lastDeviceID = deviceID
        preferences.edit { putString(lastDeviceKey(), deviceID) }
    }

    /** Boots a shut down or hibernated simulator or an Android emulator on the Mac. */
    fun start(device: RemoteDevice) {
        if (!device.canStart || state != State.Connected || device.id in starting) return
        starting = starting + device.id
        session?.post(ClientMessage.Start(device.id))
    }

    /** Opens one shown device again, or every one after reconnecting. */
    fun reopen(deviceID: String? = null) {
        val targets = deviceID?.let(::listOf) ?: screens.map { it.deviceID }
        screens = screens.map { shown ->
            if (shown.deviceID !in targets) return@map shown
            router.stop(shown.deviceID)
            router.sink(shown.deviceID)?.reset()
            shown.copy(closedReason = null, capabilities = null, stream = null)
        }
        val session = session ?: return
        if (canShowSeveral) {
            val ids = screens.map { it.deviceID }
            // The Mac keeps the devices it still shows and sends them no `opened`; leaving them out
            // first opens them anew. After reconnecting the Mac shows nothing yet and this changes nothing.
            session.post(ClientMessage.Show(ids.filter { it !in targets }))
            session.post(ClientMessage.Show(ids))
            focusedID?.let { session.post(ClientMessage.Focus(it)) }
        } else {
            screens.firstOrNull()?.let { session.post(ClientMessage.Open(it.deviceID)) }
        }
    }

    fun closeScreen() {
        stopRecording()
        stopAudio()
        router.stopAll()
        if (screens.isNotEmpty()) session?.post(ClientMessage.Close)
        pendingReady.clear()
        screens = emptyList()
        focusedID = null
        layout = Layout.FOCUSED
        previewSlots = emptyList()
        videoSizes = emptyMap()
        deck.reset()
        updateStatistics()
    }

    /** Connects a shown device's video view. */
    fun setVideo(sink: VideoSink, deviceID: String) {
        if (router.setSink(sink, deviceID)) requestKeyFrame()
    }

    fun removeVideo(sink: VideoSink, deviceID: String) = router.removeSink(sink, deviceID)

    /** Notes the size of a shown device's picture, for its window and recordings. */
    fun noteVideoSize(size: IntSize, deviceID: String) {
        if (size == IntSize.Zero || videoSizes[deviceID] == size || screens.none { it.deviceID == deviceID }) return
        videoSizes = videoSizes + (deviceID to size)
    }

    /** The Mac sends every shown device a key frame, so requests from views that appear together go as one. */
    fun requestKeyFrame() {
        if (keyFrameJob != null) return
        keyFrameJob = scope.launch {
            delay(50)
            keyFrameJob = null
            session?.post(ClientMessage.Keyframe)
        }
    }

    // MARK: Input

    fun send(message: ClientMessage) {
        when (message) {
            // This phone itself: what it sends would land on this screen, here, and go out again.
            is ClientMessage.Touch, is ClientMessage.Text, is ClientMessage.Key ->
                if (isThisDevice(focusedID)) return refuseControllingThisDevice()
            else -> Unit
        }
        session?.post(message)
    }

    private fun refuseControllingThisDevice() {
        val now = SystemClock.elapsedRealtime()
        if (now - refusedControlAt < 3000 && refusedControlAt != 0L) return
        refusedControlAt = now
        notify(string(R.string.cannot_control_this_device, ThisDevice.name))
    }

    /** Typed text, in messages the Mac takes. */
    fun type(text: String) {
        text.chunked(REMOTE_TEXT_LIMIT).forEach { send(ClientMessage.Text(it)) }
    }

    /** A mouse's secondary click goes back, as in scrcpy, on devices with a back button. */
    fun secondaryClick(deviceID: String) {
        val shown = screens.firstOrNull { it.deviceID == deviceID } ?: return
        if (shown.capabilities?.buttons?.contains("back") != true) return
        focus(deviceID)
        send(ClientMessage.Press("back"))
    }

    /** Turns a shown device's display on while the Mac says it is off. */
    fun wake(deviceID: String) {
        val shown = screens.firstOrNull { it.deviceID == deviceID } ?: return
        if (shown.capabilities?.wake != true) return
        focus(deviceID)
        send(ClientMessage.Wake)
    }

    // MARK: Sound

    /** Plays the focused device's sound, or stops it. */
    fun toggleAudio() {
        val focused = screen ?: return
        if (audioDeviceID == focused.deviceID) stopAudio() else startAudio(focused.deviceID)
    }

    fun startAudio(deviceID: String) {
        val shown = screens.firstOrNull { it.deviceID == deviceID }?.takeIf { it.isOpen } ?: return
        val stream = shown.stream
        if (!canPlayAudio || stream == null) return notify(string(R.string.update_mac_to_play_sound))
        if (shown.capabilities?.audio != true) {
            return notify(if (shown.platform == RemotePlatform.ANDROID) string(R.string.sound_requires_android_11) else string(R.string.sound_unsupported))
        }
        audioDeviceID = deviceID
        audioPlaying = false
        router.playAudio(stream)
        session?.post(ClientMessage.Audio(deviceID))
    }

    /** `notify` tells the Mac, which it already knows when it stopped the sound itself. */
    fun stopAudio(notify: Boolean = true) {
        if (audioDeviceID == null) return
        audioDeviceID = null
        audioPlaying = false
        router.playAudio(null)
        if (notify) session?.post(ClientMessage.Audio(null))
    }

    // MARK: Clipboard

    /** Whether the Mac can read the focused device's clipboard; older Macs cannot. */
    val canCopyFromDevice: Boolean get() = screen?.capabilities?.clipboard == true

    /** Asks for the focused device's clipboard; the reply goes onto this phone's clipboard. */
    fun copyFromDevice() {
        if (screen?.capabilities == null) return
        if (!canCopyFromDevice) return notify(string(R.string.update_mac_to_copy_text))
        session?.post(ClientMessage.ReadClipboard)
    }

    /** Pastes this phone's clipboard text into the focused field on the device. */
    fun pasteToDevice() {
        if (screen?.capabilities == null) return
        val clipboard = context.getSystemService(ClipboardManager::class.java)
        val text = clipboard.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(context)?.toString()
        if (text.isNullOrEmpty()) return notify(string(R.string.clipboard_empty, ThisDevice.name))
        paste(text)
    }

    /** Pastes text into the focused field on the focused device. */
    fun paste(text: String) {
        val focused = screen ?: return
        val capabilities = focused.capabilities ?: return
        if (text.isEmpty()) return
        // Pasted on this phone, it would land in the picture here and be pasted again.
        if (isThisDevice(focused.deviceID)) return refuseControllingThisDevice()
        // Older Macs take only short text, typed rather than pasted.
        val limit = if (capabilities.clipboard) REMOTE_CLIPBOARD_LIMIT else REMOTE_TEXT_LIMIT
        if (text.length > limit) return notify(string(R.string.text_too_long_to_paste, limit))
        session?.post(if (capabilities.clipboard) ClientMessage.Paste(text) else ClientMessage.Text(text))
        notify(string(R.string.pasted_to, focused.name))
    }

    private fun receivedClipboard(text: String, deviceID: String) {
        val shown = screens.firstOrNull { it.deviceID == deviceID } ?: return
        if (text.isEmpty()) return notify(string(R.string.device_clipboard_empty, shown.name))
        context.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText(shown.name, text))
        val line = text.lineSequence().firstOrNull() ?: text
        notify(string(R.string.copied_to, ThisDevice.name, if (line.length > 24) line.take(24) + "…" else line))
    }

    // MARK: Recording

    val isRecording: Boolean get() = recordingStartedAt != null

    /**
     * Records the shown devices until stopped, then saves the movie to the gallery. Several devices
     * are drawn together in a grid at their picture sizes; the sound playing now is recorded too.
     */
    private var recordingName: String? = null

    fun startRecording() {
        if (isRecording || screen?.isOpen != true) return
        val audio = router.playingAudioConfiguration
        val recorder: MovieRecorder = if (screens.size > 1) {
            CompositeRecorder(context, screens.map { it.deviceID }, videoSizes, audio)
        } else {
            ScreenRecorder(context, screens[0].deviceID, audio)
        }
        recorder.onNeedsKeyFrame = { scope.launch { requestKeyFrame() } }
        recorder.onInterrupted = { message -> scope.launch { stopRecording(message) } }
        if (!recorder.start()) return notify(string(R.string.recording_could_not_start))
        this.recorder = recorder
        // The file is named for what it shows: one device, or the first of those side by side.
        recordingName = if (screens.size > 1) string(R.string.name_and_more_devices, screens[0].name, screens.size) else screens[0].name
        router.setRecorder(recorder)
        recordingStartedAt = SystemClock.elapsedRealtime()
    }

    /** `reason` explains a recording that ended on its own. */
    fun stopRecording(reason: String? = null) {
        val recorder = recorder ?: return
        this.recorder = null
        router.setRecorder(null)
        recordingStartedAt = null
        val name = recordingName ?: string(R.string.device)
        recordingName = null
        // Finishing outlives the connection's scope, which a closing page cancels.
        CoroutineScope(Dispatchers.Main.immediate).launch {
            when (val result = recorder.finish()) {
                is RecordingResult.Saved -> VideoSaver.save(context, result.file, name)
                    .onSuccess { notify(reason?.let { string(R.string.message_saved_to_gallery, it) } ?: string(R.string.recording_saved_to_gallery)) }
                    .onFailure { notify(string(R.string.recording_save_failed, it.message ?: it.javaClass.simpleName)) }
                RecordingResult.Empty -> notify(reason ?: string(R.string.nothing_was_recorded))
                is RecordingResult.Failed -> notify(string(R.string.recording_save_failed, result.message))
            }
        }
    }

    // MARK: Statistics

    /** Measures the focused device's stream twice a second while the figures are shown. */
    private fun updateStatistics() {
        val wanted = statisticsShown && state == State.Connected && screen?.isOpen == true
        if (!wanted) {
            statsJob?.cancel()
            statsJob = null
            stats.clear()
            return
        }
        if (statsJob != null) return
        stats.clear()
        statsJob = scope.launch {
            var last = SystemClock.elapsedRealtime()
            while (isActive) {
                session?.post(ClientMessage.Ping(RemoteSession.monotonicMicros()))
                delay(500)
                val now = SystemClock.elapsedRealtime()
                val seconds = ((now - last) / 1000.0).coerceAtLeast(0.001)
                last = now
                val (frames, bytes) = screen?.deviceID?.let(router::takeReceived) ?: (0L to 0L)
                stats.fps = frames / seconds
                stats.bitrateMbps = bytes * 8 / seconds / 1_000_000
            }
        }
    }

    // MARK: Events

    fun notify(message: String) {
        notice = message
        noticeJob?.cancel()
        noticeJob = scope.launch {
            delay(3000)
            notice = null
        }
    }

    private fun handle(event: RemoteSession.Event) {
        when (event) {
            is RemoteSession.Event.Message -> handle(event.message)
            is RemoteSession.Event.Video -> router.deliver(event.packet)
            is RemoteSession.Event.Audio -> router.deliver(event.packet)
            is RemoteSession.Event.Screenshot -> {
                val name = screen?.name ?: string(R.string.device)
                scope.launch {
                    ScreenshotSaver.save(context, event.screenshot.png, name)
                        .onSuccess { notify(string(R.string.screenshot_saved_to_gallery)) }
                        .onFailure { notify(string(R.string.screenshot_save_failed, it.message ?: it.javaClass.simpleName)) }
                }
            }
        }
    }

    private fun handle(message: ServerMessage) {
        when (message) {
            is ServerMessage.Devices -> {
                devices = message.devices
                hasDeviceList = true
                for (id in pendingReady.toList()) if (message.devices.any { it.id == id }) startFinished(id)
            }
            is ServerMessage.Opened -> {
                val index = screens.indexOfFirst { it.deviceID == message.deviceID }
                if (index < 0) return
                val previousStream = screens[index].stream
                screens = screens.toMutableList().also {
                    it[index] = it[index].copy(capabilities = message.capabilities, closedReason = null, stream = message.stream,
                                             width = message.width, height = message.height)
                }
                router.accept(message.deviceID, message.stream)
                if (audioDeviceID == message.deviceID && message.stream != null && message.stream != previousStream) {
                    // Opened anew, such as after reconnecting: ask for the sound again.
                    audioPlaying = false
                    router.playAudio(message.stream)
                    session?.post(ClientMessage.Audio(message.deviceID))
                }
                updateStatistics()
            }
            is ServerMessage.Closed -> {
                val index = screens.indexOfFirst { it.deviceID == message.deviceID }
                if (index < 0) return
                router.stop(message.deviceID)
                screens = screens.toMutableList().also {
                    it[index] = it[index].copy(closedReason = message.reason.orEmpty())
                }
                // Side by side, the other devices go on being recorded.
                if (screens.size == 1) stopRecording()
                if (audioDeviceID == message.deviceID) stopAudio(notify = false)
                updateStatistics()
            }
            is ServerMessage.Audio -> {
                if (audioDeviceID != message.deviceID) return
                if (message.playing) {
                    audioPlaying = true
                } else {
                    stopAudio(notify = false)
                    message.reason?.let(::notify)
                }
            }
            is ServerMessage.Started -> {
                starting = starting - message.deviceID
                startFinished(message.readyID)
            }
            is ServerMessage.StartFailed -> {
                starting = starting - message.deviceID
                notify(string(R.string.start_failed, device(message.deviceID)?.name ?: string(R.string.simulator), message.reason))
            }
            is ServerMessage.Clipboard -> receivedClipboard(message.text, message.deviceID)
            is ServerMessage.Notice -> notify(message.message)
            is ServerMessage.Error -> if (message.fatal) state = State.Failed(message.message) else notify(message.message)
            is ServerMessage.Pong -> {
                if (!statisticsShown) return
                val now = RemoteSession.monotonicMicros()
                if (now >= message.sentAt) {
                    val sample = (now - message.sentAt) / 1000.0
                    stats.rttMs = stats.rttMs?.let { it * 0.5 + sample * 0.5 } ?: sample
                }
                message.encodeMs?.let { stats.encodeMs = it }
            }
            is ServerMessage.Challenge, is ServerMessage.Welcome, is ServerMessage.Paired -> Unit
        }
    }

    /** Whether a simulator started from this phone opens as soon as it is ready. */
    var opensStartedDevices: Boolean
        get() = preferences.getBoolean(OPENS_STARTED_DEVICES, true)
        set(value) = preferences.edit { putBoolean(OPENS_STARTED_DEVICES, value) }

    private fun startFinished(readyID: String) {
        val device = device(readyID)
        if (device == null) {
            // The ready device may differ from the one started, as an Android emulator's does;
            // it opens once the device list has it.
            pendingReady.add(readyID)
            return
        }
        pendingReady.remove(readyID)
        val opens = opensStartedDevices
        when {
            opens && screens.isEmpty() -> readyToOpen = device
            opens && canShowSeveral && screens.none { it.deviceID == device.id } -> {
                // Adding it would end the recording.
                if (isRecording) return notify(string(R.string.ready_after_recording, device.name))
                // Joins the devices shown where they are: the stack of small windows, or the stage.
                add(listOf(device.id))
                notify(string(R.string.device_started, device.name))
            }
            else -> notify(string(R.string.device_started, device.name))
        }
    }

    private companion object {
        const val OPENS_STARTED_DEVICES = "opensStartedDevices"
        const val STAGE_STYLE = "remoteStageStyle"
        const val SHOWS_STATISTICS = "showStreamStatistics"
    }
}
