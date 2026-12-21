package cn.andysheng.phoneuse.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import cn.andysheng.phoneuse.mobile.AppViewModel

/**
 * The Macs, one Mac's devices, and the shown devices over them: the iPhone app's split view and
 * full-screen cover as one stack, where Back goes up a level.
 */
@Composable
fun AppRoot(model: AppViewModel) {
    val store = model.store
    val connection = model.connection
    var repairing by remember { mutableStateOf<PairingTarget?>(null) }

    LaunchedEffect(store.hosts) { model.hostsChanged() }

    Box(Modifier.fillMaxSize()) {
        AnimatedContent(
            targetState = connection,
            transitionSpec = {
                if (targetState != null) slideInHorizontally { it / 3 } + fadeIn() togetherWith fadeOut()
                else fadeIn() togetherWith slideOutHorizontally { it / 3 } + fadeOut()
            },
            label = "page",
        ) { shown ->
            if (shown == null) {
                HostListScreen(store, open = model::open)
            } else {
                BackHandler { model.close() }
                DeviceListScreen(
                    shown,
                    back = model::close,
                    repair = {
                        val host = store.host(shown.host.hostID) ?: shown.host
                        repairing = store.nearby(host)?.let { PairingTarget.Nearby(it) } ?: PairingTarget.Address(host)
                    },
                )
            }
        }
        // The devices fill the screen over their Mac's list, which stays as it was.
        AnimatedVisibility(
            visible = connection?.isExpanded == true,
            enter = slideInVertically { it / 4 } + fadeIn(),
            exit = slideOutVertically { it / 4 } + fadeOut(),
        ) {
            val current = remember { mutableStateOf(connection) }
            if (connection != null) current.value = connection
            current.value?.let { RemoteScreen(it, showList = it::minimize) }
        }
    }

    repairing?.let { target ->
        PairingSheet(target, store, dismiss = { repairing = null }) { host ->
            repairing = null
            model.open(host)
        }
    }
}
