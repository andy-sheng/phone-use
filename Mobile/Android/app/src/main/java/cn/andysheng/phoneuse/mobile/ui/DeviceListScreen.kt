package cn.andysheng.phoneuse.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.outlined.Circle
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material.icons.outlined.ExpandLess
import androidx.compose.material.icons.outlined.ExpandMore
import androidx.compose.material.icons.outlined.Lan
import androidx.compose.material.icons.outlined.Link
import androidx.compose.material.icons.outlined.OpenInFull
import androidx.compose.material.icons.outlined.PhoneAndroid
import androidx.compose.material.icons.outlined.PhoneIphone
import androidx.compose.material.icons.outlined.PlayCircle
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Slideshow
import androidx.compose.material.icons.outlined.TabletMac
import androidx.compose.material.icons.outlined.Checklist
import androidx.compose.material.icons.outlined.AddToQueue
import androidx.compose.material.icons.outlined.CancelPresentation
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.connection.LayoutChoice
import cn.andysheng.phoneuse.mobile.connection.MacConnection
import cn.andysheng.phoneuse.mobile.connection.ThisDevice
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.mobile.ui.theme.PhoneUseColors
import cn.andysheng.phoneuse.remote.RemoteDevice
import cn.andysheng.phoneuse.remote.RemotePlatform
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** The devices available through one paired Mac. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DeviceListScreen(connection: MacConnection, back: () -> Unit, repair: () -> Unit) {
    var showingSimulators by remember { mutableStateOf(false) }
    var selecting by remember { mutableStateOf(false) }
    /** Choosing devices to show at once, in the order chosen. */
    val selection = remember { mutableStateListOf<String>() }
    var refreshing by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()

    val readyIDs = connection.devices.filter { it.isReady }.map { it.id }
    val canSelectSeveral = connection.state == MacConnection.State.Connected && connection.canShowSeveral && readyIDs.size >= 2
    val chosen = selection.filter { it in readyIDs }
    val allSelected = readyIDs.isNotEmpty() && readyIDs.all { it in selection }

    fun setSelecting(on: Boolean) {
        selection.clear()
        selecting = on
    }

    fun open(device: RemoteDevice) {
        if (connection.screens.any { it.deviceID == device.id }) connection.expand(device.id) else connection.open(device)
    }

    LaunchedEffect(connection) { connection.connectIfNeeded() }
    LaunchedEffect(canSelectSeveral) { if (!canSelectSeveral) setSelecting(false) }
    LaunchedEffect(connection.readyToOpen) {
        val device = connection.readyToOpen ?: return@LaunchedEffect
        connection.readyToOpen = null
        showingSimulators = false
        connection.open(device)
    }
    val windowed = connection.layout == MacConnection.Layout.WINDOWS && connection.isShowing

    BackHandler(enabled = selecting) { setSelecting(false) }

    Box(Modifier.fillMaxSize()) {
        Scaffold(
            topBar = {
                TopAppBar(
                    title = { Text(if (selecting) stringResource(R.string.choose_devices) else stringResource(R.string.devices)) },
                    navigationIcon = {
                        if (selecting) {
                            IconButton(onClick = { setSelecting(false) }) { Icon(Icons.Outlined.Close, contentDescription = stringResource(R.string.cancel)) }
                        } else {
                            IconButton(onClick = back) { Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = stringResource(R.string.back)) }
                        }
                    },
                    actions = {
                        if (selecting) {
                            TextButton(onClick = {
                                if (allSelected) selection.clear() else selection.addAll(readyIDs.filter { it !in selection })
                            }) { Text(if (allSelected) stringResource(R.string.deselect_all) else stringResource(R.string.select_all)) }
                        } else {
                            if (windowed && connection.showsSeveral) StageMenu(connection)
                            if (connection.state == MacConnection.State.Connected && connection.devices.any { it.isVirtual }) {
                                IconButton(onClick = { showingSimulators = true }) {
                                    Icon(Icons.Outlined.Slideshow, contentDescription = stringResource(R.string.simulators))
                                }
                            }
                            if (canSelectSeveral) TextButton(onClick = { setSelecting(true) }) { Text(stringResource(R.string.select)) }
                        }
                    },
                    colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.background),
                )
            },
            bottomBar = {
                Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
                    if (selecting) {
                        SelectionBar(connection, chosen) { setSelecting(false) }
                    } else {
                        AnimatedVisibility(
                            visible = connection.notice != null && !connection.isExpanded,
                            enter = slideInVertically { it } + fadeIn(), exit = slideOutVertically { it } + fadeOut(),
                        ) {
                            NoticeBar(connection.notice ?: "")
                        }
                        // A recording goes on behind the small windows; it can stop here too.
                        val startedAt = connection.recordingStartedAt
                        AnimatedVisibility(
                            visible = startedAt != null && !connection.isExpanded,
                            enter = slideInVertically { it } + fadeIn(), exit = slideOutVertically { it } + fadeOut(),
                        ) {
                            Box(Modifier.padding(bottom = 8.dp)) {
                                RecordingIndicator(startedAt ?: 0L) { connection.stopRecording() }
                            }
                        }
                        Spacer(Modifier.navigationBarsPadding())
                    }
                }
            },
            containerColor = MaterialTheme.colorScheme.background,
        ) { padding ->
            PullToRefreshBox(
                isRefreshing = refreshing,
                onRefresh = {
                    refreshing = true
                    connection.refreshDevices()
                    scope.launch {
                        delay(700)
                        refreshing = false
                    }
                },
                modifier = Modifier.fillMaxSize().padding(padding),
            ) {
                ReadableColumn(Modifier.fillMaxSize()) { side ->
                    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(start = side, end = side, top = 4.dp, bottom = 24.dp)) {
                        item { HostSummary(connection) }
                        when (val state = connection.state) {
                            MacConnection.State.Connecting -> Unit
                            is MacConnection.State.Failed -> item { ConnectionFailure(state.message, connection::connect, repair) }
                            MacConnection.State.Connected -> when {
                                !connection.hasDeviceList -> item { PendingDeviceList(connection::connect) }
                                connection.devices.isEmpty() -> item { EmptyDevices() }
                                else -> {
                                    val continuable = connection.continuableDevice
                                    if (!selecting && continuable != null) item { ContinueCard(continuable) { connection.open(continuable) } }
                                    deviceSections(
                                        connection, selecting, selection, canSelectSeveral,
                                        open = ::open,
                                        toggle = { device -> if (!selection.remove(device.id)) selection.add(device.id) },
                                        startSelecting = { device -> setSelecting(true); selection.add(device.id) },
                                        showSimulators = { showingSimulators = true },
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }

        // Minimized devices float over the list, below its top bar, which stays usable to open or
        // start more. Choosing devices tucks them aside.
        if (windowed) {
            FloatingWindowsLayer(connection, Modifier.fillMaxSize().safeDrawingPadding().padding(top = TopAppBarDefaults.TopAppBarExpandedHeight),
                                 collapsed = selecting)
        }
    }

    if (showingSimulators) {
        SimulatorSheet(connection, dismiss = { showingSimulators = false }) { device ->
            showingSimulators = false
            connection.open(device)
        }
    }
}

private fun androidx.compose.foundation.lazy.LazyListScope.deviceSections(
    connection: MacConnection,
    selecting: Boolean,
    selection: List<String>,
    canSelectSeveral: Boolean,
    open: (RemoteDevice) -> Unit,
    toggle: (RemoteDevice) -> Unit,
    startSelecting: (RemoteDevice) -> Unit,
    showSimulators: () -> Unit,
) {
    val ready = connection.devices.filter { it.isReady }
    // Powered-off simulators are many and wait in the simulator sheet instead.
    val startable = connection.devices.filter { !it.isReady && it.canStart }
    val others = connection.devices.filter { !it.isReady && !it.canStart }
    if (ready.isNotEmpty()) {
        item { SectionHeader(if (selecting) stringResource(R.string.choose_devices_to_show_together) else stringResource(R.string.ready_to_control, ready.size)) }
        item {
            GroupCard {
                ready.forEachIndexed { index, device ->
                    if (index > 0) HorizontalDivider(Modifier.padding(start = 74.dp))
                    if (selecting) {
                        DeviceRow(device, selected = device.id in selection, modifier = Modifier.combinedClickable { toggle(device) })
                    } else {
                        ReadyDeviceRow(connection, device, canSelectSeveral, open, startSelecting)
                    }
                }
            }
        }
    }
    if (startable.isNotEmpty() && !selecting) {
        item { Spacer(Modifier.height(16.dp)) }
        item {
            GroupCard {
                Row(
                    Modifier.fillMaxWidth().combinedClickable(onClick = showSimulators).padding(horizontal = 16.dp, vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    HardwareIcon(Icons.Outlined.PlayCircle)
                    Column(Modifier.weight(1f)) {
                        Text(stringResource(R.string.start_simulator), style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                        Text(
                            if (connection.starting.isEmpty()) pluralStringResource(R.plurals.simulators_not_running, startable.size, startable.size)
                            else pluralStringResource(R.plurals.starting_simulators, connection.starting.size, connection.starting.size),
                            style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    RowChevron()
                }
            }
        }
    }
    if (others.isNotEmpty() && !selecting) {
        item { SectionHeader(stringResource(R.string.not_ready, others.size)) }
        item {
            GroupCard {
                others.forEachIndexed { index, device ->
                    if (index > 0) HorizontalDivider(Modifier.padding(start = 74.dp))
                    UnreadyDeviceRow(device)
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ReadyDeviceRow(
    connection: MacConnection,
    device: RemoteDevice,
    canSelectSeveral: Boolean,
    open: (RemoteDevice) -> Unit,
    startSelecting: (RemoteDevice) -> Unit,
) {
    var menu by remember { mutableStateOf(false) }
    val shown = connection.screens.any { it.deviceID == device.id }
    Box {
        DeviceRow(
            device, shown = shown,
            modifier = Modifier.combinedClickable(
                onClick = { open(device) }, onClickLabel = if (shown) stringResource(R.string.enlarge_hint) else stringResource(R.string.open_hint),
                onLongClick = { menu = true }, onLongClickLabel = stringResource(R.string.more_actions),
            ),
        )
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            DropdownMenuItem(text = { Text(if (shown) stringResource(R.string.enlarge) else stringResource(R.string.open)) }, leadingIcon = { Icon(Icons.Outlined.OpenInFull, null) },
                             onClick = { menu = false; open(device) })
            if (!shown && connection.isShowing && connection.canShowSeveral) {
                DropdownMenuItem(text = { Text(stringResource(R.string.add_to_floating_window)) }, leadingIcon = { Icon(Icons.Outlined.AddToQueue, null) },
                                 onClick = { menu = false; connection.addToWindows(device) })
            }
            if (shown) {
                DropdownMenuItem(text = { Text(stringResource(R.string.close_screen)) }, leadingIcon = { Icon(Icons.Outlined.CancelPresentation, null) },
                                 onClick = { menu = false; connection.stopShowing(device.id) })
            }
            if (canSelectSeveral) {
                DropdownMenuItem(text = { Text(stringResource(R.string.select_several_devices)) }, leadingIcon = { Icon(Icons.Outlined.Checklist, null) },
                                 onClick = { menu = false; startSelecting(device) })
            }
        }
    }
}

@Composable
private fun UnreadyDeviceRow(device: RemoteDevice) {
    val error = device.error?.takeIf { it.isNotEmpty() }
    if (error == null) return DeviceRow(device)
    var expanded by remember { mutableStateOf(false) }
    Column {
        DeviceRow(device, expandable = expanded, modifier = Modifier.combinedClickable { expanded = !expanded })
        if (expanded) {
            Text(
                error, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(start = 74.dp, end = 16.dp, bottom = 12.dp),
            )
        }
    }
}

@Composable
private fun DeviceRow(
    device: RemoteDevice,
    modifier: Modifier = Modifier,
    selected: Boolean? = null,
    shown: Boolean = false,
    expandable: Boolean? = null,
) {
    Row(
        modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        DeviceIcon(device)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(device.name, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                PlatformMark(device.platform, Modifier.size(14.dp))
                Text(device.metadata, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            device.occupant?.let { AgentTag(it, Modifier.padding(top = 2.dp)) }
            if (!device.isReady) {
                Text(device.guidance, style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(top = 2.dp))
            }
        }
        when {
            selected != null -> Icon(
                if (selected) Icons.Filled.CheckCircle else Icons.Outlined.Circle, contentDescription = if (selected) stringResource(R.string.device_selected) else null,
                tint = if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outline,
                modifier = Modifier.size(26.dp),
            )
            shown -> Tag(stringResource(R.string.in_floating_window))
            expandable != null -> Icon(if (expandable) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, contentDescription = stringResource(R.string.details),
                                       tint = MaterialTheme.colorScheme.onSurfaceVariant)
            device.isReady -> RowChevron()
        }
    }
}

/** "iOS 18.2 · USB · Locked". */
private val RemoteDevice.metadata: String
    get() {
        val version = osVersion.orEmpty()
        val system = if (version.isEmpty()) systemName else "$systemName $version"
        val connectionName = when (connection) {
            "usb" -> "USB"
            "network" -> "Wi-Fi"
            "simulator", "emulator" -> string(R.string.connection_simulator)
            "snapshot" -> string(R.string.hibernated_simulator)
            else -> connection
        }
        val screen = when {
            !isReady -> ""
            screenOff == true -> string(R.string.screen_off)
            locked == true -> string(R.string.locked)
            else -> ""
        }
        val here = if (ThisDevice.isThis(this)) string(R.string.this_device_kind, ThisDevice.name) else ""
        return listOf(system, connectionName, here, screen).filter { it.isNotEmpty() }.joinToString(" · ")
    }

private val RemoteDevice.guidance: String
    get() = when {
        state == "probing" -> if (error.isNullOrEmpty()) string(R.string.device_identifying) else string(R.string.device_not_identified)
        state == "untrusted" || state == "unauthorized" ->
            if (platform == RemotePlatform.ANDROID) string(R.string.device_needs_usb_debugging) else string(R.string.device_needs_trust)
        state == "developerModeOff" -> string(R.string.device_needs_developer_mode)
        state == "developerImageMissing" -> string(R.string.device_needs_developer_image)
        state == "wirelessPairingExpired" -> string(R.string.device_wifi_pairing_expired)
        state == "offline" && platform == RemotePlatform.ANDROID -> string(R.string.device_offline)
        state == "disconnected" && (connection == "simulator" || connection == "emulator") -> string(R.string.device_simulator_stopped)
        state == "offline" || state == "disconnected" -> string(R.string.device_disconnected)
        else -> string(R.string.device_check_on_mac)
    }

@Composable
private fun HostSummary(connection: MacConnection) {
    HeaderCard {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(connection.hostName, color = Color.White, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold)
                val connected = connection.state == MacConnection.State.Connected
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    val tint = if (connected) PhoneUseColors.mint else Color.White
                    when (connection.state) {
                        MacConnection.State.Connecting -> {
                            CircularProgressIndicator(Modifier.size(14.dp), color = Color.White, strokeWidth = 2.dp)
                            Text(stringResource(R.string.connecting), color = tint, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
                        }
                        MacConnection.State.Connected -> {
                            Icon(Icons.Outlined.Lan, contentDescription = null, tint = tint, modifier = Modifier.size(16.dp))
                            Text(stringResource(R.string.connected_over_network), color = tint, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
                        }
                        is MacConnection.State.Failed -> {
                            Icon(Icons.Outlined.ErrorOutline, contentDescription = null, tint = tint, modifier = Modifier.size(16.dp))
                            Text(stringResource(R.string.connection_failed), color = tint, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
                        }
                    }
                }
            }
            MacIcon(connection.macKind, size = 64.dp, onDark = true)
        }
    }
}

@Composable
private fun ContinueCard(device: RemoteDevice, open: () -> Unit) {
    GroupCard(Modifier.padding(top = 16.dp)) {
        Row(
            Modifier.fillMaxWidth().combinedClickable(onClick = open, onClickLabel = stringResource(R.string.continue_controlling_device, device.name))
                .padding(horizontal = 16.dp, vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Box(Modifier.size(46.dp).background(PhoneUseColors.mint, CircleShape), contentAlignment = Alignment.Center) {
                Icon(Icons.Filled.PlayArrow, contentDescription = null, tint = PhoneUseColors.ink)
            }
            Column {
                Text(stringResource(R.string.continue_controlling), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Text(device.name, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
            }
        }
    }
}

@Composable
private fun EmptyDevices() {
    Column(Modifier.fillMaxWidth().padding(vertical = 32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Row(verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(14.dp)) {
            val tint = MaterialTheme.colorScheme.primary
            Icon(Icons.Outlined.PhoneIphone, null, tint = tint, modifier = Modifier.size(40.dp))
            Icon(Icons.Outlined.TabletMac, null, tint = tint, modifier = Modifier.size(58.dp))
            Icon(Icons.Outlined.PhoneAndroid, null, tint = tint, modifier = Modifier.size(40.dp))
        }
        Spacer(Modifier.height(20.dp))
        Text(stringResource(R.string.no_devices_yet), style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
        Spacer(Modifier.height(12.dp))
        Text(
            stringResource(R.string.no_devices_hint),
            style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
            textAlign = TextAlign.Center, modifier = Modifier.widthIn(max = 330.dp),
        )
    }
}

@Composable
private fun ConnectionFailure(message: String, reconnect: () -> Unit, repair: () -> Unit) = Column {
    GroupCard(Modifier.padding(top = 16.dp)) {
        Text(message, style = MaterialTheme.typography.bodyLarge, modifier = Modifier.padding(16.dp))
        HorizontalDivider()
        TextButton(onClick = reconnect, modifier = Modifier.padding(horizontal = 4.dp)) {
            Icon(Icons.Outlined.Refresh, null, modifier = Modifier.size(18.dp))
            Spacer(Modifier.width(8.dp))
            Text(stringResource(R.string.reconnect))
        }
        HorizontalDivider()
        TextButton(onClick = repair, modifier = Modifier.padding(horizontal = 4.dp)) {
            Icon(Icons.Outlined.Link, null, modifier = Modifier.size(18.dp))
            Spacer(Modifier.width(8.dp))
            Text(stringResource(R.string.pair_again))
        }
    }
    Text(
        stringResource(R.string.connection_failed_hint),
        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
    )
}

/** Discovery can still recover while the Mac is starting its device service. */
@Composable
private fun PendingDeviceList(retry: () -> Unit) {
    var delayed by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) {
        delay(6000)
        delayed = true
    }
    GroupCard(Modifier.padding(top = 16.dp)) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                Text(stringResource(R.string.reading_devices))
            }
            if (delayed) {
                Text(stringResource(R.string.reading_devices_hint),
                     style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                OutlinedButton(onClick = retry) { Text(stringResource(R.string.reconnect)) }
            }
        }
    }
}

@Composable
private fun SelectionBar(connection: MacConnection, chosen: List<String>, done: () -> Unit) {
    val added = chosen.count { id -> connection.screens.none { it.deviceID == id } }
    val title = when {
        chosen.isEmpty() -> stringResource(R.string.choose_devices_to_show)
        !connection.isShowing -> pluralStringResource(R.plurals.open_devices, chosen.size, chosen.size)
        added > 0 -> stringResource(R.string.add_to_stage, added)
        else -> stringResource(R.string.show_stage)
    }
    Surface(color = MaterialTheme.colorScheme.surfaceContainer, modifier = Modifier.fillMaxWidth()) {
        Box(Modifier.navigationBarsPadding().padding(horizontal = 20.dp, vertical = 10.dp), contentAlignment = Alignment.Center) {
            Button(
                onClick = {
                    val single = chosen.singleOrNull()?.takeIf { !connection.isShowing }?.let { id -> connection.devices.firstOrNull { it.id == id } }
                    if (single != null) connection.open(single) else connection.showOnStage(chosen)
                    done()
                },
                enabled = chosen.isNotEmpty(),
                modifier = Modifier.widthIn(max = 560.dp).fillMaxWidth().height(50.dp),
                colors = ButtonDefaults.buttonColors(containerColor = PhoneUseColors.mint, contentColor = PhoneUseColors.ink),
            ) { Text(title, fontWeight = FontWeight.SemiBold) }
        }
    }
}

/** Puts the devices in small windows together on the stage, primary or equal-sized. */
@Composable
private fun StageMenu(connection: MacConnection) {
    var open by remember { mutableStateOf(false) }
    Box {
        IconButton(onClick = { open = true }) {
            val style = if (connection.stageStyle == MacConnection.StageStyle.PRIMARY) LayoutChoice.PRIMARY else LayoutChoice.GRID
            Icon(style.icon, contentDescription = stringResource(R.string.stage))
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            Text(
                stringResource(R.string.show_together_on_stage), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            )
            for (choice in listOf(LayoutChoice.PRIMARY, LayoutChoice.GRID)) {
                DropdownMenuItem(
                    text = { Text(stringResource(choice.title)) }, leadingIcon = { Icon(choice.icon, null) },
                    onClick = { open = false; connection.setLayout(choice) },
                )
            }
        }
    }
}
