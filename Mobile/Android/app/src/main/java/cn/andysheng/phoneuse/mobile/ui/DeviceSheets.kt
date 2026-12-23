package cn.andysheng.phoneuse.mobile.ui

import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AddCircle
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.connection.MacConnection
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.mobile.ui.theme.PhoneUseColors
import cn.andysheng.phoneuse.remote.RemoteDevice
import cn.andysheng.phoneuse.remote.RemotePlatform

private enum class PlatformFilter { ALL, IOS, ANDROID }

private fun RemoteDevice.matches(query: String): Boolean {
    val q = query.trim()
    return q.isEmpty() || name.contains(q, ignoreCase = true) || osVersion.orEmpty().contains(q, ignoreCase = true)
}

/** A sheet's title row with its closing button. */
@Composable
private fun SheetTitle(title: String, done: () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(start = 24.dp, end = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(title, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
        TextButton(onClick = done) { Text(stringResource(R.string.done), fontWeight = FontWeight.SemiBold) }
    }
}

@Composable
private fun SearchField(query: String, placeholder: String, onChange: (String) -> Unit) {
    OutlinedTextField(
        value = query, onValueChange = onChange, singleLine = true,
        placeholder = { Text(placeholder) },
        leadingIcon = { Icon(Icons.Outlined.Search, contentDescription = null) },
        shape = RoundedCornerShape(14.dp),
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
    )
}

@Composable
private fun ToggleRow(title: String, checked: Boolean, onChange: (Boolean) -> Unit) {
    Row(
        Modifier.fillMaxWidth().combinedClickable { onChange(!checked) }.padding(horizontal = 16.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(title, style = MaterialTheme.typography.bodyLarge, modifier = Modifier.weight(1f))
        Switch(checked = checked, onCheckedChange = onChange)
    }
}

@Composable
private fun Footer(text: String) {
    Text(text, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
         modifier = Modifier.padding(horizontal = 20.dp, vertical = 8.dp))
}

private fun LazyListScope.group(header: String?, items: List<RemoteDevice>, row: @Composable (RemoteDevice) -> Unit) {
    if (items.isEmpty()) return
    if (header != null) item { SectionHeader(header, Modifier.padding(horizontal = 16.dp)) }
    item {
        GroupCard(Modifier.padding(horizontal = 16.dp)) {
            items.forEachIndexed { index, device ->
                if (index > 0) HorizontalDivider(Modifier.padding(start = 70.dp))
                row(device)
            }
        }
    }
}

@Composable
private fun SheetDeviceRow(device: RemoteDevice, detail: String?, modifier: Modifier = Modifier, accessory: @Composable () -> Unit) {
    Row(
        modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        DeviceIcon(device, size = 40.dp)
        Column(Modifier.weight(1f)) {
            Text(device.name, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, maxLines = 2)
            if (!detail.isNullOrEmpty()) {
                Text(detail, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        accessory()
    }
}

@Composable
private fun Starting() {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
        Text(stringResource(R.string.starting), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

/** The Mac's simulators and emulators: start a shut down or hibernated one, or open a running one. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SimulatorSheet(connection: MacConnection, dismiss: () -> Unit, open: (RemoteDevice) -> Unit) {
    var query by remember { mutableStateOf("") }
    var platform by remember { mutableStateOf(PlatformFilter.ALL) }
    var opensStarted by remember { mutableStateOf(connection.opensStartedDevices) }
    val devices = connection.devices.filter { device ->
        device.isVirtual && device.matches(query) && when (platform) {
            PlatformFilter.ALL -> true
            PlatformFilter.IOS -> device.platform == RemotePlatform.IOS
            PlatformFilter.ANDROID -> device.platform == RemotePlatform.ANDROID
        }
    }
    val running = devices.filter { it.isReady }
    val startable = devices.filter { !it.isReady && it.canStart }
    val unavailable = devices.filter { !it.isReady && !it.canStart }
    fun RemoteDevice.detail(): String {
        val version = osVersion?.let { "$systemName $it" } ?: systemName
        return if (this.connection == "snapshot") string(R.string.name_hibernated, version) else version
    }

    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        SheetTitle(stringResource(R.string.simulators), dismiss)
        SearchField(query, stringResource(R.string.search_simulators)) { query = it }
        LazyColumn(contentPadding = PaddingValues(bottom = 24.dp), modifier = Modifier.navigationBarsPadding()) {
            item {
                SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp)) {
                    PlatformFilter.entries.forEachIndexed { index, choice ->
                        SegmentedButton(
                            selected = platform == choice, onClick = { platform = choice },
                            shape = SegmentedButtonDefaults.itemShape(index, PlatformFilter.entries.size),
                        ) { Text(when (choice) {
                                PlatformFilter.ALL -> stringResource(R.string.all)
                                PlatformFilter.IOS -> "iOS"
                                PlatformFilter.ANDROID -> "Android"
                            }) }
                    }
                }
            }
            item {
                Column {
                    GroupCard(Modifier.padding(start = 16.dp, end = 16.dp, top = 12.dp)) {
                        ToggleRow(stringResource(R.string.open_automatically), opensStarted) {
                            opensStarted = it
                            connection.opensStartedDevices = it
                        }
                    }
                    Footer(stringResource(R.string.open_automatically_hint))
                }
            }
            if (devices.isEmpty()) {
                item {
                    Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                        Text(if (query.isEmpty()) stringResource(R.string.no_simulators) else stringResource(R.string.no_results_for, query), style = MaterialTheme.typography.titleMedium,
                             fontWeight = FontWeight.SemiBold)
                        Spacer(Modifier.height(8.dp))
                        Text(
                            if (query.isEmpty()) stringResource(R.string.no_simulators_hint) else stringResource(R.string.no_results_hint),
                            style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                            textAlign = TextAlign.Center,
                        )
                    }
                }
            }
            group(string(R.string.running), running) { device ->
                SheetDeviceRow(device, device.detail()) {
                    Button(
                        onClick = { open(device) },
                        colors = ButtonDefaults.buttonColors(containerColor = PhoneUseColors.mint, contentColor = PhoneUseColors.ink),
                    ) { Text(stringResource(R.string.open)) }
                }
            }
            group(string(R.string.ready_to_start), startable) { device ->
                SheetDeviceRow(device, device.detail()) {
                    if (device.id in connection.starting) {
                        Starting()
                    } else {
                        OutlinedButton(onClick = { connection.start(device) }) {
                            Icon(Icons.Filled.PlayArrow, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.size(4.dp))
                            Text(stringResource(R.string.start))
                        }
                    }
                }
            }
            if (unavailable.isNotEmpty()) {
                group(string(R.string.start_on_mac), unavailable) { device -> SheetDeviceRow(device, device.detail()) {} }
                item {
                    Footer(stringResource(R.string.start_on_mac_hint))
                }
            }
        }
    }
}

/**
 * Devices to show with those on screen: ready ones join at once; simulators and emulators start
 * here and join once ready.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AddDevicesSheet(connection: MacConnection, dismiss: () -> Unit, showList: () -> Unit) {
    var query by remember { mutableStateOf("") }
    var opensStarted by remember { mutableStateOf(connection.opensStartedDevices) }
    fun isShown(device: RemoteDevice) = connection.screens.any { it.deviceID == device.id }
    val ready = connection.devices.filter { it.isReady && !isShown(it) && it.matches(query) }
    val startable = connection.devices.filter { !it.isReady && it.canStart && it.matches(query) }
    val shown = connection.devices.filter { isShown(it) && it.matches(query) }
    /** Devices waiting for the user to agree to end the recording. */
    var confirming by remember { mutableStateOf<List<RemoteDevice>?>(null) }
    fun finishAdding(devices: List<RemoteDevice>) {
        confirming = null
        connection.add(devices.map { it.id })
        dismiss()
    }
    fun add(devices: List<RemoteDevice>) {
        if (connection.isRecording) confirming = devices else finishAdding(devices)
    }
    fun RemoteDevice.version(): String? = osVersion?.takeIf { it.isNotEmpty() }?.let { "$systemName $it" }

    ModalBottomSheet(onDismissRequest = dismiss) {
        SheetTitle(stringResource(R.string.add_devices), dismiss)
        SearchField(query, stringResource(R.string.search_devices)) { query = it }
        LazyColumn(contentPadding = PaddingValues(bottom = 24.dp), modifier = Modifier.navigationBarsPadding()) {
            if (ready.isEmpty() && startable.isEmpty() && query.isEmpty()) {
                item {
                    Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                        Text(stringResource(R.string.no_other_devices_to_add), style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                        Spacer(Modifier.height(8.dp))
                        Text(stringResource(R.string.no_other_devices_hint), style = MaterialTheme.typography.bodyMedium,
                             color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
                        Spacer(Modifier.height(16.dp))
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedButton(onClick = connection::refreshDevices) { Text(stringResource(R.string.refresh)) }
                            TextButton(onClick = { dismiss(); showList() }) { Text(stringResource(R.string.back_to_device_list)) }
                        }
                    }
                }
            }
            if (ready.isNotEmpty()) {
                item { SectionHeader(stringResource(R.string.available_devices), Modifier.padding(horizontal = 16.dp)) }
                item {
                    GroupCard(Modifier.padding(horizontal = 16.dp)) {
                        if (ready.size > 1) {
                            TextButton(onClick = { add(ready) }, modifier = Modifier.padding(horizontal = 4.dp)) {
                                Text(stringResource(R.string.add_all, ready.size))
                            }
                            HorizontalDivider()
                        }
                        ready.forEachIndexed { index, device ->
                            if (index > 0) HorizontalDivider(Modifier.padding(start = 70.dp))
                            SheetDeviceRow(device, device.version(), Modifier.combinedClickable { add(listOf(device)) }) {
                                Icon(Icons.Filled.AddCircle, contentDescription = stringResource(R.string.add), tint = MaterialTheme.colorScheme.primary,
                                     modifier = Modifier.size(28.dp))
                            }
                        }
                    }
                }
            }
            if (startable.isNotEmpty()) {
                group(string(R.string.start_simulator), startable) { device ->
                    val starting = device.id in connection.starting
                    SheetDeviceRow(device, device.version(), Modifier.combinedClickable(enabled = !starting) { connection.start(device) }) {
                        if (starting) Starting()
                        else Text(stringResource(R.string.start), style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold,
                                  color = MaterialTheme.colorScheme.primary)
                    }
                }
                item {
                    Column {
                        GroupCard(Modifier.padding(start = 16.dp, end = 16.dp, top = 12.dp)) {
                            ToggleRow(stringResource(R.string.add_automatically), opensStarted) {
                                opensStarted = it
                                connection.opensStartedDevices = it
                            }
                        }
                        Footer(if (opensStarted) stringResource(R.string.add_automatically_hint) else stringResource(R.string.add_manually_hint))
                    }
                }
            }
            group(string(R.string.already_shown), shown) { device ->
                SheetDeviceRow(device, device.version()) {
                    Text(stringResource(R.string.shown), style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold,
                         color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }
    confirming?.let { devices ->
        AlertDialog(
            onDismissRequest = { confirming = null },
            title = { Text(stringResource(R.string.adding_ends_recording)) },
            confirmButton = { TextButton(onClick = { finishAdding(devices) }) { Text(stringResource(R.string.end_recording_and_add)) } },
            dismissButton = { TextButton(onClick = { confirming = null }) { Text(stringResource(R.string.cancel)) } },
        )
    }
}
