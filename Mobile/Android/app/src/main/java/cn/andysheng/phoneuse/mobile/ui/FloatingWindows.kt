package cn.andysheng.phoneuse.mobile.ui

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.VectorConverter
import androidx.compose.animation.core.spring
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.LastPage
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.ChevronLeft
import androidx.compose.material.icons.outlined.ChevronRight
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.DesktopAccessDisabled
import androidx.compose.material.icons.outlined.FilterNone
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.MoreVert
import androidx.compose.material.icons.outlined.NightsStay
import androidx.compose.material.icons.outlined.OpenInFull
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.SignalWifiStatusbarConnectedNoInternet4
import androidx.compose.material.icons.outlined.FirstPage
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.zIndex
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.connection.FloatingDeckPlacement
import cn.andysheng.phoneuse.mobile.connection.LayoutChoice
import cn.andysheng.phoneuse.mobile.connection.MacConnection
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.mobile.ui.theme.PhoneUseColors
import kotlinx.coroutines.launch
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

private const val MARGIN = 10f
private const val TAB_WIDTH = 28f
private const val TAB_HEIGHT = 68f
/** Windows behind the top one that show their edges. */
private const val VISIBLE_LAYERS = 3
/**
 * How much of the top window has to hang past a side of the screen when let go for the stack to
 * tuck away. Flinging toward a side only moves the stack there.
 */
private const val STASH_SHARE = 0.35f
/** How far the tab has to come out of its side to bring the stack back. */
private const val UNSTASH_PULL = 24f
private const val CORNER = 14

/** The stack's windows in dp: the top one, the ones behind it nearest first, and everything they cover. */
private class StackGeometry(val front: Rect, val backs: List<Rect>, val box: Rect)

/**
 * The shown devices that float in small windows, over the device list or over the device in front,
 * stacked like windows on a desk: the one on top plays in full, up to two more show their edges
 * behind it, and a count tells how many there are. Tap the top window to bring it up, its count to
 * see and switch between all of them, drag the stack to either side, or push it a good way off the
 * screen and let go to tuck it away; tap or pull out the tab it leaves to bring it back. Touches
 * between and around the windows pass through.
 */
@Composable
fun FloatingWindowsLayer(connection: MacConnection, modifier: Modifier = Modifier, collapsed: Boolean = false) {
    val deck = connection.deck
    val members = connection.windowed
    var showingSwitcher by remember { mutableStateOf(false) }
    if (members.isEmpty()) return
    BoxWithConstraints(modifier.fillMaxSize()) {
        val bounds = Rect(MARGIN, MARGIN, maxWidth.value - MARGIN, maxHeight.value - MARGIN)
        if (bounds.width <= 0 || bounds.height <= 0) return@BoxWithConstraints
        val stack = stackGeometry(connection, members, deck.placement, bounds)
        val tucked = deck.placement.stashed || collapsed
        if (tucked) {
            StashedTab(connection, members.size, stack, bounds, collapsed, showSwitcher = { showingSwitcher = true })
        } else {
            Stack(connection, members, stack, bounds, showSwitcher = { showingSwitcher = true })
        }
    }
    if (showingSwitcher) DeckSwitcher(connection) { showingSwitcher = false }
}

@Composable
private fun Stack(connection: MacConnection, members: List<MacConnection.Screen>, stack: StackGeometry, bounds: Rect,
                  showSwitcher: () -> Unit) {
    val deck = connection.deck
    val density = LocalDensity.current
    val haptics = LocalHapticFeedback.current
    val scope = rememberCoroutineScope()
    // Where the top window is drawn, in dp: at rest, following the finger, or settling.
    val position = remember { Animatable(stack.front.topLeft, Offset.VectorConverter) }
    var dragging by remember { mutableStateOf(false) }
    var tucking by remember { mutableStateOf(false) }
    val target = stack.front.topLeft
    LaunchedEffect(target) {
        if (!dragging) position.animateTo(target, spring(dampingRatio = 0.84f, stiffness = Spring.StiffnessMediumLow))
    }
    val currentStack by rememberUpdatedState(stack)
    val currentBounds by rememberUpdatedState(bounds)
    val currentMembers by rememberUpdatedState(members)
    val frontFor = { placement: FloatingDeckPlacement ->
        stackGeometry(connection, currentMembers, placement, currentBounds).front.topLeft
    }
    val moved = position.value - stack.front.topLeft
    val count = members.size
    for ((depth, screen) in members.take(VISIBLE_LAYERS).withIndex()) {
        val frame = if (depth == 0) stack.front else stack.backs[depth - 1]
        val offset = frame.topLeft + moved
        androidx.compose.runtime.key(screen.deviceID) {
            DeckCard(
                connection, screen, depth, count, showSwitcher,
                Modifier.zIndex(-depth.toFloat())
                    .offset { with(density) { IntOffset(offset.x.dp.roundToPx(), offset.y.dp.roundToPx()) } }
                    .size(frame.width.dp, frame.height.dp)
                    .alpha(if (tucking) 0.6f else 1f)
                    .then(if (depth == 0) Modifier.pointerInput(Unit) {
                        val tracker = VelocityTracker()
                        var translation = Offset.Zero
                        detectDragGestures(
                            onDragStart = {
                                dragging = true
                                translation = Offset.Zero
                                tracker.resetTracking()
                            },
                            onDrag = { change, amount ->
                                change.consume()
                                tracker.addPosition(change.uptimeMillis, change.position)
                                translation += Offset(amount.x / density.density, amount.y / density.density)
                                val geometry = currentStack
                                scope.launch { position.snapTo(geometry.front.topLeft + translation) }
                                val pushed = overhang(geometry.front, translation.x, currentBounds)?.let { it.second >= STASH_SHARE } == true
                                if (pushed && !tucking) haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                tucking = pushed
                            },
                            onDragEnd = {
                                val velocity = tracker.calculateVelocity()
                                // Where a fling would carry the stack, like a scroll view's deceleration.
                                val predicted = translation + Offset(velocity.x, velocity.y) * (0.2f / density.density)
                                val placement = rest(currentStack, currentBounds, translation, predicted)
                                deck.placement = placement
                                dragging = false
                                tucking = false
                                if (!placement.stashed) {
                                    scope.launch {
                                        position.animateTo(frontFor(placement), spring(dampingRatio = 0.84f, stiffness = Spring.StiffnessMediumLow))
                                    }
                                }
                            },
                            onDragCancel = {
                                dragging = false
                                tucking = false
                                scope.launch { position.animateTo(currentStack.front.topLeft) }
                            },
                        )
                    } else Modifier),
            )
        }
    }
}

/** What shows of the tucked stack: tap it or pull it out of its side to bring the stack back, or hold it to see every window. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun StashedTab(connection: MacConnection, count: Int, stack: StackGeometry, bounds: Rect, collapsed: Boolean,
                       showSwitcher: () -> Unit) {
    val deck = connection.deck
    val trailing = deck.placement.trailing
    val density = LocalDensity.current
    var pull by remember { mutableStateOf(Offset.Zero) }
    val x = if (trailing) bounds.right + MARGIN - 44f else bounds.left - MARGIN
    val y = (stack.front.center.y - TAB_HEIGHT / 2).coerceIn(bounds.top, max(bounds.top, bounds.bottom - TAB_HEIGHT))
    // Follows the finger into the screen and along the side, never past the edge.
    val outward = if (trailing) min(0f, pull.x) else max(0f, pull.x)
    val shape = if (trailing) RoundedCornerShape(topStart = 12.dp, bottomStart = 12.dp) else RoundedCornerShape(topEnd = 12.dp, bottomEnd = 12.dp)
    val deviceCount = pluralStringResource(R.plurals.device_count, count, count)
    Box(
        Modifier.offset { with(density) { IntOffset((x + outward).dp.roundToPx(), (y + pull.y).dp.roundToPx()) } }
            .size(44.dp, TAB_HEIGHT.dp)
            .combinedClickable(onLongClick = showSwitcher) {
                if (collapsed) showSwitcher() else deck.placement = deck.placement.copy(stashed = false)
            }
            .then(if (collapsed) Modifier else Modifier.pointerInput(trailing) {
                detectDragGestures(
                    onDrag = { change, amount ->
                        change.consume()
                        pull += Offset(amount.x / density.density, amount.y / density.density)
                    },
                    onDragEnd = {
                        val pulled = if (trailing) -pull.x else pull.x
                        val free = bounds.height - stack.box.height
                        val top = (stack.box.top + pull.y).coerceIn(bounds.top, bounds.top + max(0f, free))
                        deck.placement = FloatingDeckPlacement(
                            trailing = trailing, height = if (free > 0) ((top - bounds.top) / free).toDouble() else 0.0,
                            stashed = pulled < UNSTASH_PULL,
                        )
                        pull = Offset.Zero
                    },
                    onDragCancel = { pull = Offset.Zero },
                )
            })
            .semantics {
                contentDescription = string(R.string.floating_window_tucked)
                stateDescription = deviceCount
            },
        contentAlignment = if (trailing) Alignment.CenterEnd else Alignment.CenterStart,
    ) {
        Column(
            Modifier.size(TAB_WIDTH.dp, TAB_HEIGHT.dp).background(Color(0xE0262A2B), shape),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.Center,
        ) {
            Icon(if (trailing) Icons.Outlined.ChevronLeft else Icons.Outlined.ChevronRight, null, tint = Color.White)
            if (count > 1) Text("$count", color = Color.White, fontSize = 11.sp, fontWeight = FontWeight.Bold)
        }
    }
}

/** One device in the stack: its live picture, and on top of the stack also its name, a button that stops showing it, and the count. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun DeckCard(connection: MacConnection, screen: MacConnection.Screen, depth: Int, count: Int,
                     showSwitcher: () -> Unit, modifier: Modifier) {
    val video = rememberDeviceVideo(connection, screen.deviceID)
    val hasPicture = screen.isOpen && video.hasPicture && !connection.isDisplayOff(screen.deviceID)
    val onTop = depth == 0
    var menu by remember { mutableStateOf(false) }
    val shape = RoundedCornerShape(CORNER.dp)
    Box(
        modifier.shadow(12.dp, shape).clip(shape).background(Color.Black)
            .border(1.dp, Color.White.copy(alpha = if (onTop) 0.24f else 0.16f), shape)
            .then(if (onTop) Modifier.combinedClickable(onClickLabel = stringResource(R.string.enlarge), onLongClick = { menu = true }) {
                connection.expand(screen.deviceID)
            } else Modifier)
            .semantics {
                contentDescription = string(R.string.name_floating_window, screen.name)
                stateDescription = buildList {
                    if (count > 1) add(string(R.string.device_count_in_all, count))
                    if (connection.audioDeviceID == screen.deviceID) add(string(R.string.playing_sound))
                    if (screen.closedReason != null) add(string(R.string.screen_closed))
                }.joinToString("，")
            },
    ) {
        // Input goes to devices brought up; a window only shows its device.
        if (screen.isOpen) DeviceVideoView(connection, video, Modifier.fillMaxSize(), interactive = false, embedded = true)
        if (!hasPicture && onTop) {
            Box(Modifier.fillMaxSize().background(Color.Black), contentAlignment = Alignment.Center) { CardStatus(connection, screen) }
        }
        if (!onTop) Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = if (depth == 1) 0.18f else 0.32f)))
        if (onTop) {
            DeviceNameLabel(connection, screen, Modifier.align(Alignment.BottomCenter))
            Row(Modifier.fillMaxWidth().align(Alignment.TopCenter), verticalAlignment = Alignment.CenterVertically) {
                Box(
                    Modifier.size(44.dp).clickable(onClickLabel = stringResource(R.string.close_named, screen.name)) { connection.stopShowing(screen.deviceID) },
                    contentAlignment = Alignment.Center,
                ) {
                    Box(Modifier.size(24.dp).background(Color.Black.copy(alpha = 0.55f), CircleShape), contentAlignment = Alignment.Center) {
                        Icon(Icons.Outlined.Close, stringResource(R.string.close_named, screen.name), tint = Color.White, modifier = Modifier.size(12.dp))
                    }
                }
                Spacer(Modifier.weight(1f))
                if (count > 1) {
                    Box(Modifier.height(44.dp).clickable(onClickLabel = stringResource(R.string.show_all_floating_windows), onClick = showSwitcher).padding(horizontal = 6.dp),
                        contentAlignment = Alignment.Center) {
                        Row(
                            Modifier.height(24.dp).background(Color.Black.copy(alpha = 0.55f), CircleShape).padding(horizontal = 7.dp),
                            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp),
                        ) {
                            Icon(Icons.Outlined.FilterNone, null, tint = Color.White, modifier = Modifier.size(11.dp))
                            Text("$count", color = Color.White, fontSize = 10.sp, fontWeight = FontWeight.Bold)
                        }
                    }
                }
            }
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            DeckActions(connection, screen, count, showSwitcher) { menu = false }
        }
    }
}

@Composable
private fun CardStatus(connection: MacConnection, screen: MacConnection.Screen) {
    val tint = Color.White.copy(alpha = 0.7f)
    when {
        screen.closedReason != null -> Icon(Icons.Outlined.DesktopAccessDisabled, null, tint = tint)
        connection.state is MacConnection.State.Failed -> Icon(Icons.Outlined.SignalWifiStatusbarConnectedNoInternet4, null, tint = tint)
        screen.isOpen && connection.isDisplayOff(screen.deviceID) ->
            Icon(if (connection.isLocked(screen.deviceID)) Icons.Outlined.Lock else Icons.Outlined.NightsStay, null, tint = tint)
        else -> CircularProgressIndicator(Modifier.size(18.dp), color = Color.White, strokeWidth = 2.dp)
    }
}

/** The top window's actions, held down. */
@Composable
private fun DeckActions(connection: MacConnection, screen: MacConnection.Screen, count: Int, showSwitcher: () -> Unit, done: () -> Unit) {
    val id = screen.deviceID
    val deck = connection.deck
    DropdownMenuItem(text = { Text(stringResource(R.string.enlarge)) }, leadingIcon = { Icon(Icons.Outlined.OpenInFull, null) },
                     onClick = { done(); connection.expand(id) })
    if (connection.showsSeveral) {
        DropdownMenuItem(text = { Text(stringResource(R.string.make_main_screen)) }, leadingIcon = { Icon(LayoutChoice.PRIMARY.icon, null) },
                         onClick = { done(); connection.setLayout(LayoutChoice.PRIMARY, id) })
        DropdownMenuItem(text = { Text(stringResource(R.string.show_at_equal_size)) }, leadingIcon = { Icon(LayoutChoice.GRID.icon, null) },
                         onClick = { done(); connection.setLayout(LayoutChoice.GRID, id) })
    }
    if (count > 1) {
        DropdownMenuItem(text = { Text(stringResource(R.string.show_all_floating_windows)) }, leadingIcon = { Icon(Icons.Outlined.FilterNone, null) },
                         onClick = { done(); showSwitcher() })
    }
    DropdownMenuItem(
        text = { Text(stringResource(R.string.tuck_to_edge)) },
        leadingIcon = {
            Icon(if (deck.placement.trailing) Icons.AutoMirrored.Outlined.LastPage else Icons.Outlined.FirstPage, null)
        },
        onClick = { done(); deck.placement = deck.placement.copy(stashed = true) },
    )
    if (screen.closedReason != null) {
        DropdownMenuItem(text = { Text(stringResource(R.string.reopen)) }, leadingIcon = { Icon(Icons.Outlined.Refresh, null) },
                         onClick = { done(); connection.reopen(id) })
    }
    HorizontalDivider()
    DropdownMenuItem(text = { Text(stringResource(R.string.close_named, screen.name)) }, leadingIcon = { Icon(Icons.Outlined.Close, null) },
                     onClick = { done(); connection.stopShowing(id) })
}

/** Every window in the stack by name: bring one to the top, bring it up, put it on the stage or close it, without dragging anything. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun DeckSwitcher(connection: MacConnection, dismiss: () -> Unit) {
    val members = connection.windowed
    var query by remember { mutableStateOf("") }
    LaunchedEffect(members.size) { if (members.size <= 1) dismiss() }
    ModalBottomSheet(onDismissRequest = dismiss) {
        Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.floating_windows_count, members.size), style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f))
            TextButton(onClick = dismiss) { Text(stringResource(R.string.done)) }
        }
        if (members.size >= 10) {
            OutlinedTextField(query, { query = it }, placeholder = { Text(stringResource(R.string.search_devices)) }, singleLine = true,
                              modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp))
        }
        val shown = if (query.isBlank()) members else members.filter { it.name.contains(query.trim(), ignoreCase = true) }
        val top = members.firstOrNull()?.deviceID
        LazyColumn(Modifier.fillMaxWidth().padding(bottom = 16.dp)) {
            items(shown, key = { it.deviceID }) { screen -> SwitcherRow(connection, screen, screen.deviceID == top, dismiss) }
        }
    }
}

@Composable
private fun SwitcherRow(connection: MacConnection, screen: MacConnection.Screen, onTop: Boolean, done: () -> Unit) {
    val id = screen.deviceID
    var menu by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Row(
            Modifier.weight(1f).clip(RoundedCornerShape(12.dp))
                .clickable(onClickLabel = stringResource(R.string.bring_to_top_hint)) { connection.bringToFront(id); done() }
                .padding(horizontal = 8.dp, vertical = 10.dp)
                .semantics { stateDescription = if (onTop) string(R.string.on_top) else "" },
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Icon(Icons.Outlined.Check, null, tint = MaterialTheme.colorScheme.primary,
                 modifier = Modifier.size(18.dp).alpha(if (onTop) 1f else 0f))
            connection.device(id)?.let { DeviceIcon(it, size = 34.dp) }
            Column(Modifier.weight(1f)) {
                Text(screen.name, style = MaterialTheme.typography.titleSmall, maxLines = 2)
                val detail = when {
                    screen.closedReason != null -> stringResource(R.string.screen_closed)
                    screen.isOpening -> stringResource(R.string.opening)
                    connection.audioDeviceID == id -> stringResource(R.string.playing_sound)
                    else -> connection.occupant(id)?.title
                }
                if (detail != null) Text(detail, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        OutlinedButton(onClick = { done(); connection.expand(id) }) { Text(stringResource(R.string.enlarge)) }
        Box {
            Box(Modifier.size(44.dp).clip(CircleShape).clickable(onClickLabel = stringResource(R.string.more_actions_for, screen.name)) { menu = true },
                contentAlignment = Alignment.Center) {
                Icon(Icons.Outlined.MoreVert, stringResource(R.string.more_actions_for, screen.name))
            }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                if (connection.showsSeveral) {
                    DropdownMenuItem(text = { Text(stringResource(R.string.make_main_screen)) }, leadingIcon = { Icon(LayoutChoice.PRIMARY.icon, null) },
                                     onClick = { menu = false; done(); connection.setLayout(LayoutChoice.PRIMARY, id) })
                    DropdownMenuItem(text = { Text(stringResource(R.string.show_at_equal_size)) }, leadingIcon = { Icon(LayoutChoice.GRID.icon, null) },
                                     onClick = { menu = false; done(); connection.setLayout(LayoutChoice.GRID, id) })
                }
                if (screen.closedReason != null) {
                    DropdownMenuItem(text = { Text(stringResource(R.string.reopen)) }, leadingIcon = { Icon(Icons.Outlined.Refresh, null) },
                                     onClick = { menu = false; connection.reopen(id) })
                }
                HorizontalDivider()
                DropdownMenuItem(text = { Text(stringResource(R.string.close_named, screen.name)) }, leadingIcon = { Icon(Icons.Outlined.Close, null) },
                                 onClick = { menu = false; connection.stopShowing(id) })
            }
        }
    }
}

// MARK: Geometry

/**
 * The top window against its side, and the ones behind it stepping out toward the middle of the
 * screen and down, or up when the stack rests in the lower half.
 */
private fun stackGeometry(connection: MacConnection, members: List<MacConnection.Screen>, placement: FloatingDeckPlacement,
                          bounds: Rect): StackGeometry {
    val layers = min(members.size, VISIBLE_LAYERS)
    val step = Offset(12f, 10f)
    val behind = Offset(step.x * max(0, layers - 1), step.y * max(0, layers - 1))
    val (width, height) = cardSize(members.firstOrNull()?.deviceID?.let(connection::tallness) ?: DEFAULT_TALLNESS, bounds, behind)
    val boxWidth = width + behind.x
    val boxHeight = height + behind.y
    val top = bounds.top + placement.height.toFloat().coerceIn(0f, 1f) * max(0f, bounds.height - boxHeight)
    val upward = placement.height > 0.5
    val front = Rect(
        Offset(if (placement.trailing) bounds.right - width else bounds.left, if (upward) top + boxHeight - height else top),
        androidx.compose.ui.geometry.Size(width, height),
    )
    val backs = (1 until max(layers, 1)).map { depth ->
        val scale = 1 - 0.04f * depth
        val w = width * scale
        val h = height * scale
        val x = if (placement.trailing) front.left - depth * step.x else front.right + depth * step.x - w
        val y = if (upward) front.top - depth * step.y else front.bottom + depth * step.y - h
        Rect(Offset(x, y), androidx.compose.ui.geometry.Size(w, h))
    }
    val box = backs.fold(front) { all, rect -> Rect(min(all.left, rect.left), min(all.top, rect.top), max(all.right, rect.right), max(all.bottom, rect.bottom)) }
    return StackGeometry(front, backs, box)
}

/** The top window's size: a phone's tall and thin, a tablet's or a turned phone's wide, a part of the room either way. */
private fun cardSize(ratio: Double, bounds: Rect, behind: Offset): Pair<Float, Float> {
    val longest = 178f
    val r = ratio.toFloat()
    var width: Float
    var height: Float
    if (r >= 1) {
        height = min(longest, bounds.height * 0.42f - behind.y)
        width = height / r
        val widest = bounds.width * 0.4f - behind.x
        if (width > widest) {
            width = widest
            height = widest * r
        }
    } else {
        width = min(longest, bounds.width * 0.55f - behind.x)
        height = width * r
        val tallest = bounds.height * 0.42f - behind.y
        if (height > tallest) {
            width = tallest / r
            height = tallest
        }
    }
    return max(44f, width) to max(44f, height)
}

/**
 * Where the dropped stack settles: against the side it was flung or dropped toward, keeping the
 * height it was dropped at. It tucks away only when let go with the top window pushed well past a
 * side of the screen, never for a fling alone.
 */
private fun rest(stack: StackGeometry, bounds: Rect, translation: Offset, predicted: Offset): FloatingDeckPlacement {
    val free = bounds.height - stack.box.height
    val top = (stack.box.top + translation.y).coerceIn(bounds.top, bounds.top + max(0f, free))
    val height = if (free > 0) ((top - bounds.top) / free).toDouble() else 0.0
    overhang(stack.front, translation.x, bounds)?.let { (trailing, share) ->
        if (share >= STASH_SHARE) return FloatingDeckPlacement(trailing, height, stashed = true)
    }
    return FloatingDeckPlacement(trailing = stack.box.center.x + predicted.x > bounds.center.x, height = height)
}

/** The side of the screen the top window, moved across by `dx`, hangs past, and how much of its width does. */
private fun overhang(front: Rect, dx: Float, bounds: Rect): Pair<Boolean, Float>? {
    val leading = bounds.left - MARGIN - (front.left + dx)
    val trailing = front.right + dx - (bounds.right + MARGIN)
    if (front.width <= 0 || max(leading, trailing) <= 0) return null
    return if (trailing > leading) true to trailing / front.width else false to leading / front.width
}
