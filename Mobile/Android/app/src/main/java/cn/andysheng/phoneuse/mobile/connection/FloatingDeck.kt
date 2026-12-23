package cn.andysheng.phoneuse.mobile.connection

import androidx.annotation.StringRes
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import cn.andysheng.phoneuse.mobile.R

/** Where the stack of small windows rests: against one side, part way down, or tucked past that side. */
data class FloatingDeckPlacement(
    val trailing: Boolean = true,
    /** How far down the free height the stack rests, from 0 to 1. */
    val height: Double = 0.0,
    /** Pushed past its side, leaving a tab, like a stashed Picture in Picture window. */
    val stashed: Boolean = false,
)

/**
 * The stack of small windows: which device is on top and where the stack rests. Kept apart from
 * the connection, so moving the stack redraws only the stack; the device list and the device
 * screen share it.
 */
@Stable
class FloatingDeckState {
    /** Every shown device, the top of the stack first. */
    var order by mutableStateOf(emptyList<String>())
        private set
    var placement by mutableStateOf(FloatingDeckPlacement())

    fun rank(deviceID: String): Int = order.indexOf(deviceID).takeIf { it >= 0 } ?: order.size

    /** Follows the shown devices: closed ones leave, new ones go on top in the order given. */
    fun sync(deviceIDs: List<String>) {
        val synced = deviceIDs.filter { it !in order } + order.filter { it in deviceIDs }
        if (synced != order) order = synced
    }

    fun bringToFront(deviceID: String) {
        if (order.firstOrNull() == deviceID || deviceID !in order) return
        order = listOf(deviceID) + order.filter { it != deviceID }
    }

    fun reset() {
        order = emptyList()
        placement = FloatingDeckPlacement()
    }
}

/** What fills the screen while devices are shown, named the same in every menu that offers it. */
enum class LayoutChoice(@StringRes val title: Int) {
    /** One device large, the others in the stack of small windows. */
    FOCUSED(R.string.layout_single),
    /** The stage with one device large and the others in a strip of previews. */
    PRIMARY(R.string.layout_stage_main),
    /** The stage with every device the same size. */
    GRID(R.string.layout_stage_equal),
}

/** Live streaming figures for the focused device, shown over the picture on request. */
@Stable
class StreamStats {
    var fps by mutableDoubleStateOf(0.0)
        internal set
    var bitrateMbps by mutableDoubleStateOf(0.0)
        internal set
    var rttMs by mutableStateOf<Double?>(null)
        internal set
    var encodeMs by mutableStateOf<Double?>(null)
        internal set

    /** Estimated glass-to-glass latency: the Mac's encoding plus half the round trip. */
    val latencyMs: Double? get() = rttMs?.let { (encodeMs ?: 0.0) + it * 0.5 }

    internal fun clear() {
        fps = 0.0
        bitrateMbps = 0.0
        rttMs = null
        encodeMs = null
    }
}
