package cn.andysheng.phoneuse.mobile.ui

import android.content.Context
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.VectorConverter
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.KeyboardHide
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.scale
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.core.content.edit
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private const val DIAMETER = 54f
private const val BALL_MARGIN = 6f
private const val LEADING_KEY = "floatingBallLeading"
/** How far down the available height the ball rests, from 0 to 1. */
private const val HEIGHT_KEY = "floatingBallHeight"
private const val DEFAULT_HEIGHT = 0.62f

/**
 * A round button over the device picture that the user can drag anywhere, so it never stays on what
 * they need to touch. Like AssistiveTouch it rests against the nearer side and fades while idle; the
 * rest of its area passes touches through. While typing it puts the keyboard away instead.
 */
@Composable
fun FloatingBall(title: String, keyboard: Boolean, hidden: Boolean, modifier: Modifier = Modifier, onTap: () -> Unit) {
    val preferences = LocalContext.current.getSharedPreferences("phoneuse", Context.MODE_PRIVATE)
    var leading by remember { mutableStateOf(preferences.getBoolean(LEADING_KEY, false)) }
    var height by remember { mutableFloatStateOf(preferences.getFloat(HEIGHT_KEY, DEFAULT_HEIGHT)) }
    var dragging by remember { mutableStateOf(false) }
    var idle by remember { mutableStateOf(false) }
    var lastUsed by remember { mutableLongStateOf(System.nanoTime()) }
    val density = LocalDensity.current
    val scope = rememberCoroutineScope()
    val currentTap by rememberUpdatedState(onTap)
    LaunchedEffect(lastUsed, hidden) {
        idle = false
        delay(3000)
        idle = true
    }
    val opacity by animateFloatAsState(if (hidden) 0f else if (idle && !dragging) 0.45f else 1f, label = "ball")
    BoxWithConstraints(modifier.fillMaxSize()) {
        val width = maxWidth.value
        val full = maxHeight.value
        val inset = DIAMETER / 2 + BALL_MARGIN
        fun clamped(point: Offset) = Offset(point.x.coerceIn(inset, maxOf(inset, width - inset)),
                                            point.y.coerceIn(inset, maxOf(inset, full - inset)))
        val rest = clamped(Offset(if (leading) inset else width - inset, height * full))
        val center = remember { Animatable(rest, Offset.VectorConverter) }
        LaunchedEffect(rest) { if (!dragging) center.animateTo(rest, spring(dampingRatio = 0.8f)) }
        Box(
            Modifier.offset {
                IntOffset(((center.value.x - DIAMETER / 2) * density.density).toInt(), ((center.value.y - DIAMETER / 2) * density.density).toInt())
            }
                .size(DIAMETER.dp)
                .scale(if (dragging) 1.08f else 1f)
                .alpha(opacity)
                .shadow(6.dp, CircleShape)
                .background(Color(0xB3151718), CircleShape)
                .then(if (hidden) Modifier else Modifier
                    .clickable(onClickLabel = title) {
                        lastUsed = System.nanoTime()
                        currentTap()
                    }
                    .pointerInput(Unit) {
                        val tracker = VelocityTracker()
                        detectDragGestures(
                            onDragStart = {
                                dragging = true
                                tracker.resetTracking()
                            },
                            onDrag = { change, amount ->
                                change.consume()
                                tracker.addPosition(change.uptimeMillis, change.position)
                                scope.launch { center.snapTo(clamped(center.value + Offset(amount.x / density.density, amount.y / density.density))) }
                            },
                            onDragEnd = {
                                // A flick toward a side sends the ball there.
                                val landing = center.value.x + tracker.calculateVelocity().x * 0.2f / density.density
                                leading = landing < width / 2
                                height = center.value.y / maxOf(full, 1f)
                                preferences.edit {
                                    putBoolean(LEADING_KEY, leading)
                                    putFloat(HEIGHT_KEY, height)
                                }
                                dragging = false
                                lastUsed = System.nanoTime()
                                scope.launch {
                                    center.animateTo(clamped(Offset(if (leading) inset else width - inset, height * full)), spring(dampingRatio = 0.8f))
                                }
                            },
                            onDragCancel = { dragging = false },
                        )
                    })
                .semantics {
                    contentDescription = title
                    onClick { currentTap(); true }
                },
            contentAlignment = Alignment.Center,
        ) {
            if (keyboard) {
                // Typing leaves no other way to put the keyboard away, so the ball does it directly.
                Icon(Icons.Outlined.KeyboardHide, null, tint = Color.White, modifier = Modifier.size(24.dp))
            } else {
                Box(Modifier.size(40.dp).background(Color.White.copy(alpha = 0.18f), CircleShape), contentAlignment = Alignment.Center) {
                    Box(Modifier.size(31.dp).background(Color.White.copy(alpha = 0.32f), CircleShape), contentAlignment = Alignment.Center) {
                        Box(Modifier.size(22.dp).background(Color.White.copy(alpha = 0.92f), CircleShape))
                    }
                }
            }
        }
    }
}
