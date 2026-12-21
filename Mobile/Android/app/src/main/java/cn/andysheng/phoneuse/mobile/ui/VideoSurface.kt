package cn.andysheng.phoneuse.mobile.ui

import androidx.compose.foundation.AndroidEmbeddedExternalSurface
import androidx.compose.foundation.AndroidExternalSurface
import androidx.compose.foundation.AndroidExternalSurfaceScope
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.isSecondaryPressed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import cn.andysheng.phoneuse.mobile.connection.MacConnection
import cn.andysheng.phoneuse.mobile.media.VideoDecoder
import cn.andysheng.phoneuse.remote.ClientMessage
import cn.andysheng.phoneuse.remote.RemoteTouchPhase

/** One shown device's decoder and what the screen knows of its picture. */
@Stable
class DeviceVideo internal constructor(val deviceID: String, connection: MacConnection) {
    /** The picture's size, 0×0 until a key frame arrives. */
    var size by mutableStateOf(IntSize.Zero)
        private set
    /** Whether a picture has been drawn since the device opened. */
    var hasPicture by mutableStateOf(false)
        private set

    val aspect: Float get() = if (size.width > 0 && size.height > 0) size.width.toFloat() / size.height else DEFAULT_ASPECT

    internal val decoder = VideoDecoder(
        onNeedsKeyFrame = connection::requestKeyFrame,
        onVideoSize = { width, height ->
            size = IntSize(width, height)
            if (width == 0) hasPicture = false else connection.noteVideoSize(size, deviceID)
        },
        onFirstFrame = { hasPicture = true },
    )

    companion object {
        /** A phone held upright, until the device's own size is known. */
        const val DEFAULT_ASPECT = 9f / 19.5f
    }
}

/** The decoder of a shown device, connected to the session while on screen. */
@Composable
fun rememberDeviceVideo(connection: MacConnection, deviceID: String): DeviceVideo {
    val video = remember(connection, deviceID) { DeviceVideo(deviceID, connection) }
    DisposableEffect(video) {
        connection.setVideo(video.decoder, deviceID)
        onDispose {
            connection.removeVideo(video.decoder, deviceID)
            video.decoder.release()
        }
    }
    return video
}

/**
 * A device's picture, fitted into the space given, that turns touches, mouse clicks and scrolls
 * into the device's own. `onActivate` replaces input while another shown device has it; the first
 * tap picks this one. A picture that is only watched, as in a small window, takes no touches at
 * all, leaving them to what holds it. An `embedded` picture is drawn within the window, so it
 * follows rounded clipping and the order of overlapping cards, at a little more cost.
 */
@Composable
fun DeviceVideoView(
    connection: MacConnection,
    video: DeviceVideo,
    modifier: Modifier = Modifier,
    receivesInput: Boolean = true,
    interactive: Boolean = true,
    embedded: Boolean = false,
    onActivate: () -> Unit = {},
) {
    val deviceID = video.deviceID
    BoxWithConstraints(modifier, contentAlignment = Alignment.Center) {
        val density = LocalDensity.current
        val aspect = video.aspect
        val (width, height) = with(density) {
            val availableWidth = maxWidth.toPx()
            val availableHeight = maxHeight.toPx()
            if (availableWidth / availableHeight > aspect) availableHeight * aspect to availableHeight
            else availableWidth to availableWidth / aspect
        }
        Box(Modifier.size(with(density) { width.toDp() }, with(density) { height.toDp() })) {
            val attach: AndroidExternalSurfaceScope.() -> Unit = {
                onSurface { surface, _, _ ->
                    video.decoder.setSurface(surface)
                    surface.onDestroyed { video.decoder.setSurface(null) }
                }
            }
            // A surface view, the quickest, lies under the window: it ignores rounded clipping and
            // stacks with other surface views in no set order. Pictures in rounded cards, which
            // may overlap, draw within the window instead.
            if (embedded) AndroidEmbeddedExternalSurface(Modifier.fillMaxSize(), onInit = attach)
            else AndroidExternalSurface(Modifier.fillMaxSize(), onInit = attach)
            if (interactive) TouchLayer(connection, deviceID, receivesInput, onActivate)
        }
    }
}

/** Sends one finger, or a mouse's clicks and wheel, to the device as touches normalized to its screen. */
@Composable
private fun TouchLayer(connection: MacConnection, deviceID: String, receivesInput: Boolean, onActivate: () -> Unit) {
    val currentReceives by rememberUpdatedState(receivesInput)
    val currentActivate by rememberUpdatedState(onActivate)
    val notch = with(LocalDensity.current) { 48.dp.toPx() }
    Box(
        Modifier.fillMaxSize().pointerInput(deviceID) {
            awaitEachGesture {
                val down = awaitFirstDown(requireUnconsumed = false)
                val event = currentEvent
                if (!currentReceives) {
                    down.consume()
                    currentActivate()
                    return@awaitEachGesture
                }
                if (down.type == PointerType.Mouse && event.buttons.isSecondaryPressed) {
                    // A mouse's secondary click goes back, as in scrcpy.
                    down.consume()
                    connection.secondaryClick(deviceID)
                    return@awaitEachGesture
                }
                fun send(phase: RemoteTouchPhase, x: Float, y: Float) {
                    val w = size.width.toFloat().coerceAtLeast(1f)
                    val h = size.height.toFloat().coerceAtLeast(1f)
                    connection.send(ClientMessage.Touch(phase, (x / w).toDouble(), (y / h).toDouble()))
                }
                down.consume()
                send(RemoteTouchPhase.BEGAN, down.position.x, down.position.y)
                var last = down.position
                var ended = false
                try {
                    while (true) {
                        val next = awaitPointerEvent()
                        val change = next.changes.firstOrNull { it.id == down.id } ?: continue
                        change.consume()
                        if (!change.pressed || next.type == PointerEventType.Release) {
                            last = change.position
                            break
                        }
                        if (change.position != last) {
                            last = change.position
                            send(RemoteTouchPhase.MOVED, last.x, last.y)
                        }
                    }
                    send(RemoteTouchPhase.ENDED, last.x, last.y)
                    ended = true
                } finally {
                    // A gesture taken away, such as by the system's back swipe, still lifts the finger.
                    if (!ended) send(RemoteTouchPhase.ENDED, last.x, last.y)
                }
            }
        }.pointerInput(deviceID) {
            // A mouse wheel drags the device's screen like a finger, so lists and pages move
            // the way the wheel turns; the finger lifts once the wheel rests.
            awaitPointerEventScope {
                var finger: Offset? = null
                fun send(phase: RemoteTouchPhase, at: Offset) {
                    val w = size.width.toFloat().coerceAtLeast(1f)
                    val h = size.height.toFloat().coerceAtLeast(1f)
                    connection.send(ClientMessage.Touch(phase, (at.x / w).toDouble().coerceIn(0.0, 1.0),
                                                        (at.y / h).toDouble().coerceIn(0.0, 1.0)))
                }
                while (true) {
                    val current = finger
                    val event = if (current == null) awaitPointerEvent()
                                else withTimeoutOrNull(150) { awaitPointerEvent() }
                    if (event == null) {
                        current?.let { send(RemoteTouchPhase.ENDED, it) }
                        finger = null
                        continue
                    }
                    if (event.type != PointerEventType.Scroll || !currentReceives) continue
                    val change = event.changes.firstOrNull() ?: continue
                    change.consume()
                    val start = finger ?: change.position.also { send(RemoteTouchPhase.BEGAN, it) }
                    val moved = start - change.scrollDelta * notch
                    send(RemoteTouchPhase.MOVED, moved)
                    finger = moved
                }
            }
        },
    )
}
