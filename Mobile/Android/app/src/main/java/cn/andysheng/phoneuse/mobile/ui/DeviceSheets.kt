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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import cn.andysheng.phoneuse.mobile.connection.MacConnection
import cn.andysheng.phoneuse.mobile.ui.theme.PhoneUseColors
import cn.andysheng.phoneuse.remote.RemoteDevice
import cn.andysheng.phoneuse.remote.RemotePlatform

private enum class PlatformFilter(val title: String) { ALL("全部"), IOS("iOS"), ANDROID("Android") }

private fun RemoteDevice.matches(query: String): Boolean {
    val q = query.trim()
    return q.isEmpty() || name.contains(q, ignoreCase = true) || osVersion.orEmpty().contains(q, ignoreCase = true)
}

/** A sheet's title row with its closing button. */
@Composable
private fun SheetTitle(title: String, done: () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(start = 24.dp, end = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(title, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
        TextButton(onClick = done) { Text("完成", fontWeight = FontWeight.SemiBold) }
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
        Text("正在启动", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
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
        return if (this.connection == "snapshot") "$version · 已休眠" else version
    }

    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        SheetTitle("模拟器", dismiss)
        SearchField(query, "搜索模拟器") { query = it }
        LazyColumn(contentPadding = PaddingValues(bottom = 24.dp), modifier = Modifier.navigationBarsPadding()) {
            item {
                SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp)) {
                    PlatformFilter.entries.forEachIndexed { index, choice ->
                        SegmentedButton(
                            selected = platform == choice, onClick = { platform = choice },
                            shape = SegmentedButtonDefaults.itemShape(index, PlatformFilter.entries.size),
                        ) { Text(choice.title) }
                    }
                }
            }
            item {
                Column {
                    GroupCard(Modifier.padding(start = 16.dp, end = 16.dp, top = 12.dp)) {
                        ToggleRow("就绪后自动打开", opensStarted) {
                            opensStarted = it
                            connection.opensStartedDevices = it
                        }
                    }
                    Footer("模拟器在 Mac 上启动完成后，直接进入远程控制。")
                }
            }
            if (devices.isEmpty()) {
                item {
                    Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                        Text(if (query.isEmpty()) "没有模拟器" else "没有找到“$query”", style = MaterialTheme.typography.titleMedium,
                             fontWeight = FontWeight.SemiBold)
                        Spacer(Modifier.height(8.dp))
                        Text(
                            if (query.isEmpty()) "在 Mac 上用 Xcode 或 Android Studio 创建模拟器后，它们会出现在这里。" else "换个关键词试试。",
                            style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                            textAlign = TextAlign.Center,
                        )
                    }
                }
            }
            group("运行中", running) { device ->
                SheetDeviceRow(device, device.detail()) {
                    Button(
                        onClick = { open(device) },
                        colors = ButtonDefaults.buttonColors(containerColor = PhoneUseColors.mint, contentColor = PhoneUseColors.ink),
                    ) { Text("打开") }
                }
            }
            group("可启动", startable) { device ->
                SheetDeviceRow(device, device.detail()) {
                    if (device.id in connection.starting) {
                        Starting()
                    } else {
                        OutlinedButton(onClick = { connection.start(device) }) {
                            Icon(Icons.Filled.PlayArrow, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.size(4.dp))
                            Text("启动")
                        }
                    }
                }
            }
            if (unavailable.isNotEmpty()) {
                group("需在 Mac 上启动", unavailable) { device -> SheetDeviceRow(device, device.detail()) {} }
                item {
                    Footer("这些模拟器暂时无法从这台手机启动。旧版 Mac 端 PhoneUse 不能启动 Android 模拟器，请更新 Mac 上的 PhoneUse，或在 Mac 上启动后再打开。")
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
        SheetTitle("添加设备", dismiss)
        SearchField(query, "搜索设备") { query = it }
        LazyColumn(contentPadding = PaddingValues(bottom = 24.dp), modifier = Modifier.navigationBarsPadding()) {
            if (ready.isEmpty() && startable.isEmpty() && query.isEmpty()) {
                item {
                    Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                        Text("暂无其他可添加的设备", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                        Spacer(Modifier.height(8.dp))
                        Text("将设备连接到 Mac，或在 Mac 上启动模拟器后刷新。", style = MaterialTheme.typography.bodyMedium,
                             color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
                        Spacer(Modifier.height(16.dp))
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedButton(onClick = connection::refreshDevices) { Text("刷新") }
                            TextButton(onClick = { dismiss(); showList() }) { Text("返回设备列表") }
                        }
                    }
                }
            }
            if (ready.isNotEmpty()) {
                item { SectionHeader("可添加的设备", Modifier.padding(horizontal = 16.dp)) }
                item {
                    GroupCard(Modifier.padding(horizontal = 16.dp)) {
                        if (ready.size > 1) {
                            TextButton(onClick = { add(ready) }, modifier = Modifier.padding(horizontal = 4.dp)) {
                                Text("全部添加（${ready.size} 台）")
                            }
                            HorizontalDivider()
                        }
                        ready.forEachIndexed { index, device ->
                            if (index > 0) HorizontalDivider(Modifier.padding(start = 70.dp))
                            SheetDeviceRow(device, device.version(), Modifier.combinedClickable { add(listOf(device)) }) {
                                Icon(Icons.Filled.AddCircle, contentDescription = "添加", tint = MaterialTheme.colorScheme.primary,
                                     modifier = Modifier.size(28.dp))
                            }
                        }
                    }
                }
            }
            if (startable.isNotEmpty()) {
                group("启动模拟器", startable) { device ->
                    val starting = device.id in connection.starting
                    SheetDeviceRow(device, device.version(), Modifier.combinedClickable(enabled = !starting) { connection.start(device) }) {
                        if (starting) Starting()
                        else Text("启动", style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold,
                                  color = MaterialTheme.colorScheme.primary)
                    }
                }
                item {
                    Column {
                        GroupCard(Modifier.padding(start = 16.dp, end = 16.dp, top = 12.dp)) {
                            ToggleRow("就绪后自动加入", opensStarted) {
                                opensStarted = it
                                connection.opensStartedDevices = it
                            }
                        }
                        Footer(if (opensStarted) "启动完成后加入当前画面的布局。" else "启动完成后，可以在这里添加。")
                    }
                }
            }
            group("已在显示", shown) { device ->
                SheetDeviceRow(device, device.version()) {
                    Text("显示中", style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold,
                         color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }
    confirming?.let { devices ->
        AlertDialog(
            onDismissRequest = { confirming = null },
            title = { Text("添加设备会结束并保存当前录屏") },
            confirmButton = { TextButton(onClick = { finishAdding(devices) }) { Text("结束录屏并添加") } },
            dismissButton = { TextButton(onClick = { confirming = null }) { Text("取消") } },
        )
    }
}
