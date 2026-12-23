package cn.andysheng.phoneuse.mobile.ui

import android.content.Intent
import android.provider.Settings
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
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowForwardIos
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Devices
import androidx.compose.material.icons.outlined.Lan
import androidx.compose.material.icons.outlined.Link
import androidx.compose.material.icons.outlined.Numbers
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.outlined.Warning
import androidx.compose.material.icons.outlined.Wifi
import androidx.compose.material.icons.outlined.WifiOff
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LargeTopAppBar
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.data.HostStore
import cn.andysheng.phoneuse.mobile.data.NearbyMac
import cn.andysheng.phoneuse.mobile.ui.theme.PhoneUseColors
import cn.andysheng.phoneuse.remote.RemoteHost
import cn.andysheng.phoneuse.remote.RemoteMacKind
import kotlinx.coroutines.delay

/** What a pairing sheet pairs with: a Mac found nearby, or one at a typed address. */
sealed class PairingTarget {
    data class Nearby(val mac: NearbyMac) : PairingTarget()
    data class Address(val host: RemoteHost?) : PairingTarget()
}

/** Paired and nearby Macs, as the iPhone app's sidebar. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun HostListScreen(store: HostStore, open: (RemoteHost) -> Unit) {
    var pairing by remember { mutableStateOf<PairingTarget?>(null) }
    var removing by remember { mutableStateOf<RemoteHost?>(null) }
    var searching by remember { mutableStateOf(true) }
    var searchAttempt by rememberSaveable { mutableIntStateOf(0) }
    val context = LocalContext.current
    val scroll = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()

    LaunchedEffect(searchAttempt) {
        // Discovery keeps listening after the initial indicator has settled.
        searching = true
        delay(4000)
        searching = false
    }

    fun refresh() {
        searchAttempt++
        store.restartBrowsing()
    }

    fun repair(host: RemoteHost) {
        pairing = store.nearby(host)?.let { PairingTarget.Nearby(it) } ?: PairingTarget.Address(host)
    }

    Scaffold(
        modifier = Modifier.nestedScroll(scroll.nestedScrollConnection),
        topBar = {
            LargeTopAppBar(
                title = { Text("PhoneUse", fontWeight = FontWeight.Bold) },
                scrollBehavior = scroll,
                colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.background),
            )
        },
        containerColor = MaterialTheme.colorScheme.background,
    ) { padding ->
        ReadableColumn(Modifier.fillMaxSize().padding(top = padding.calculateTopPadding())) { side ->
            LazyColumn(
                Modifier.fillMaxSize(),
                contentPadding = PaddingValues(start = side, end = side, bottom = padding.calculateBottomPadding() + 24.dp),
            ) {
                if (store.hosts.isEmpty()) {
                    item { ConnectionCard(Modifier.padding(top = 4.dp)) }
                }
                store.saveError?.let { error ->
                    item {
                        GroupCard(Modifier.padding(top = 16.dp)) {
                            IconRow(Icons.Outlined.Warning, error)
                            HorizontalDivider()
                            TextButton(onClick = store::save, modifier = Modifier.padding(horizontal = 8.dp)) { Text(stringResource(R.string.save_again)) }
                        }
                    }
                }
                if (store.hosts.isNotEmpty()) {
                    item { SectionHeader(stringResource(R.string.my_macs)) }
                    item {
                        GroupCard {
                            store.hosts.forEachIndexed { index, host ->
                                if (index > 0) HorizontalDivider(Modifier.padding(start = 76.dp))
                                PairedHostRow(host, store, open = { open(host) }, repair = { repair(host) }, remove = { removing = host })
                            }
                        }
                    }
                }
                item { SectionHeader(stringResource(R.string.nearby_macs)) }
                item {
                    GroupCard {
                        val unpaired = store.unpairedNearby
                        unpaired.forEachIndexed { index, mac ->
                            if (index > 0) HorizontalDivider(Modifier.padding(start = 76.dp))
                            if (mac.hostID == null) {
                                HostRow(mac.name, mac.kind, stringResource(R.string.update_phoneuse_on_mac_first), nearby = true)
                            } else {
                                HostRow(
                                    mac.name, mac.kind,
                                    if (mac.pairingOpen) stringResource(R.string.ready_to_pair) else stringResource(R.string.start_pairing_on_mac),
                                    nearby = true, canPair = true,
                                    modifier = Modifier.combinedClickable(onClick = { pairing = PairingTarget.Nearby(mac) }),
                                )
                            }
                        }
                        if (unpaired.isNotEmpty()) HorizontalDivider(Modifier.padding(start = 16.dp))
                        val browseError = store.browseError
                        if (browseError != null) {
                            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                    Icon(Icons.Outlined.WifiOff, contentDescription = null)
                                    Text(stringResource(R.string.cannot_look_for_macs), style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                                }
                                Text(browseError, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    OutlinedButton(onClick = {
                                        context.startActivity(Intent(Settings.ACTION_WIFI_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                                    }) { Text(stringResource(R.string.open_settings)) }
                                    OutlinedButton(onClick = ::refresh) { Text(stringResource(R.string.search_again)) }
                                }
                            }
                            HorizontalDivider(Modifier.padding(start = 16.dp))
                        } else if (unpaired.isEmpty()) {
                            Row(
                                Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(start = 16.dp, end = 4.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Box(Modifier.width(24.dp), contentAlignment = Alignment.Center) {
                                    if (searching) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                                    else Icon(Icons.Outlined.Search, contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                                }
                                Spacer(Modifier.width(12.dp))
                                Text(
                                    when {
                                        searching -> stringResource(R.string.looking_for_nearby_macs)
                                        store.hosts.isEmpty() -> stringResource(R.string.no_nearby_macs_found)
                                        else -> stringResource(R.string.no_other_macs_found)
                                    },
                                    style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    modifier = Modifier.weight(1f),
                                )
                                if (!searching) {
                                    IconButton(onClick = ::refresh) {
                                        Icon(Icons.Outlined.Refresh, contentDescription = stringResource(R.string.search_again), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                                    }
                                }
                            }
                            HorizontalDivider(Modifier.padding(start = 16.dp))
                        }
                        Row(
                            Modifier.fillMaxWidth().combinedClickable(onClick = { pairing = PairingTarget.Address(null) })
                                .heightIn(min = 52.dp).padding(horizontal = 16.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Icon(Icons.Outlined.Lan, contentDescription = null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.width(24.dp))
                            Spacer(Modifier.width(12.dp))
                            Text(stringResource(R.string.pair_by_address_menu), style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium,
                                 color = MaterialTheme.colorScheme.primary, modifier = Modifier.weight(1f))
                            Icon(Icons.AutoMirrored.Filled.ArrowForwardIos, contentDescription = null,
                                 tint = MaterialTheme.colorScheme.outline, modifier = Modifier.size(14.dp))
                        }
                    }
                }
                if (store.hosts.isEmpty() && store.unpairedNearby.isEmpty() && store.browseError == null) {
                    item { SectionHeader(stringResource(R.string.get_ready_on_mac)) }
                    item {
                        GroupCard {
                            IconRow(Icons.Outlined.Settings, stringResource(R.string.pairing_step_remote_access))
                            HorizontalDivider(Modifier.padding(start = 52.dp))
                            IconRow(Icons.Outlined.Numbers, stringResource(R.string.pairing_step_code))
                        }
                    }
                }
            }
        }
    }

    pairing?.let { target ->
        PairingSheet(target, store, dismiss = { pairing = null }) { host ->
            pairing = null
            open(host)
        }
    }

    removing?.let { host ->
        AlertDialog(
            onDismissRequest = { removing = null },
            title = { Text(stringResource(R.string.remove_mac_title, host.hostName)) },
            text = { Text(stringResource(R.string.remove_mac_message)) },
            confirmButton = {
                TextButton(onClick = { store.remove(host); removing = null }) {
                    Text(stringResource(R.string.remove), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = { TextButton(onClick = { removing = null }) { Text(stringResource(R.string.cancel)) } },
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun PairedHostRow(host: RemoteHost, store: HostStore, open: () -> Unit, repair: () -> Unit, remove: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    val nearby = store.nearby(host)
    val detail = when {
        nearby != null -> stringResource(R.string.nearby)
        host.enteredAddress != null -> host.enteredAddress!!.formatted(host.port)
        else -> host.addresses.firstOrNull() ?: stringResource(R.string.not_nearby)
    }
    Box {
        HostRow(
            host.hostName, RemoteMacKind.of(host.hostModel ?: nearby?.model, host.hostName), detail,
            nearby = nearby != null, chevron = true,
            modifier = Modifier.combinedClickable(onClick = open, onLongClick = { menu = true }, onLongClickLabel = stringResource(R.string.more_actions)),
        )
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            DropdownMenuItem(text = { Text(stringResource(R.string.pair_again)) }, leadingIcon = { Icon(Icons.Outlined.Link, null) },
                             onClick = { menu = false; repair() })
            DropdownMenuItem(text = { Text(stringResource(R.string.remove), color = MaterialTheme.colorScheme.error) },
                             leadingIcon = { Icon(Icons.Outlined.Delete, null, tint = MaterialTheme.colorScheme.error) },
                             onClick = { menu = false; remove() })
        }
    }
}

@Composable
private fun HostRow(
    name: String,
    kind: RemoteMacKind?,
    detail: String,
    nearby: Boolean,
    modifier: Modifier = Modifier,
    canPair: Boolean = false,
    chevron: Boolean = false,
) {
    Row(
        modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        MacIcon(kind, dimmed = !nearby)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(name, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                if (nearby) Icon(Icons.Outlined.Wifi, contentDescription = stringResource(R.string.local_network), modifier = Modifier.size(14.dp),
                                 tint = MaterialTheme.colorScheme.onSurfaceVariant)
                Text(detail, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        if (canPair) {
            val accent = MaterialTheme.colorScheme.primary
            Text(
                stringResource(R.string.pair), style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold, color = accent,
                modifier = Modifier.background(accent.copy(alpha = 0.1f), CircleShape).padding(horizontal = 13.dp, vertical = 7.dp),
            )
        } else if (chevron) {
            Icon(Icons.AutoMirrored.Filled.ArrowForwardIos, contentDescription = null, tint = MaterialTheme.colorScheme.outline, modifier = Modifier.size(14.dp))
        }
    }
}

@Composable
private fun IconRow(icon: ImageVector, text: String) {
    Row(Modifier.fillMaxWidth().padding(16.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Icon(icon, contentDescription = null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(24.dp))
        Text(text, style = MaterialTheme.typography.bodyMedium)
    }
}

@Composable
private fun ConnectionCard(modifier: Modifier = Modifier) {
    HeaderCard(modifier) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(14.dp)) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(9.dp)) {
                Text(stringResource(R.string.connect_to_mac), color = Color.White, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
                Text(stringResource(R.string.connect_to_mac_hint), color = Color.White.copy(alpha = 0.85f),
                     style = MaterialTheme.typography.bodyMedium)
            }
            Icon(Icons.Outlined.Devices, contentDescription = null, tint = PhoneUseColors.mint, modifier = Modifier.size(64.dp))
        }
    }
}
