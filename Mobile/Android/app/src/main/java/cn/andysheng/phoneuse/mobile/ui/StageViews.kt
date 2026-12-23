package cn.andysheng.phoneuse.mobile.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.VolumeUp
import androidx.compose.material.icons.automirrored.outlined.ViewQuilt
import androidx.compose.material.icons.outlined.AutoAwesome
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.ChevronLeft
import androidx.compose.material.icons.outlined.ChevronRight
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.CropPortrait
import androidx.compose.material.icons.outlined.DesktopAccessDisabled
import androidx.compose.material.icons.outlined.GridView
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.NightsStay
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.connection.LayoutChoice
import cn.andysheng.phoneuse.mobile.connection.MacConnection
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.mobile.ui.theme.PhoneUseColors
import cn.andysheng.phoneuse.remote.RemoteGrid
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

val LayoutChoice.icon: ImageVector
    get() = when (this) {
        LayoutChoice.FOCUSED -> Icons.Outlined.CropPortrait
        LayoutChoice.PRIMARY -> Icons.AutoMirrored.Outlined.ViewQuilt
        LayoutChoice.GRID -> Icons.Outlined.GridView
    }

/** The layout choices as a menu's checked items. */
@Composable
fun LayoutChoiceItems(current: LayoutChoice, choices: List<LayoutChoice> = LayoutChoice.entries, choose: (LayoutChoice) -> Unit) {
    for (choice in choices) {
        DropdownMenuItem(
            text = { Text(stringResource(choice.title)) },
            leadingIcon = { Icon(choice.icon, null) },
            trailingIcon = { if (choice == current) Icon(Icons.Outlined.Check, null) },
            onClick = { choose(choice) },
        )
    }
}

/** How much taller than wide a device's picture is: its own once known, a phone's until then. */
fun MacConnection.tallness(deviceID: String): Double {
    val size = videoSizes[deviceID]
    if (size != null && size.width > 0 && size.height > 0) return size.height.toDouble() / size.width
    val screen = screens.firstOrNull { it.deviceID == deviceID }
    if (screen != null && screen.width > 0 && screen.height > 0) return screen.height.toDouble() / screen.width
    return DEFAULT_TALLNESS
}

/** A phone held upright. */
const val DEFAULT_TALLNESS = 2.16

// MARK: Equal stage

private const val STAGE_SPACING = 4
private const val PAGE_BAR_HEIGHT = 44
/** The narrowest cell a finger still hits reliably. */
private const val MINIMUM_CELL_WIDTH = 64.0

/**
 * Every shown device the same size, as large as the screen allows them all to be. When that would
 * make them too small to touch accurately, they go onto pages, turned with buttons so a swipe on a
 * picture still reaches its device.
 */
@Composable
fun EqualStage(connection: MacConnection, modifier: Modifier = Modifier) {
    val screens = connection.screens
    // As tall as the tallest picture, so every device fits its cell.
    val aspect = screens.maxOfOrNull { connection.tallness(it.deviceID) } ?: DEFAULT_TALLNESS
    var page by remember { mutableIntStateOf(0) }
    BoxWithConstraints(modifier.padding(STAGE_SPACING.dp)) {
        val width = maxWidth.value.toDouble()
        val height = maxHeight.value.toDouble()
        val all = RemoteGrid.pageCapacity(screens.size, aspect, width, height, STAGE_SPACING.toDouble(), MINIMUM_CELL_WIDTH)
        val perPage = if (all >= screens.size) max(screens.size, 1)
                      else RemoteGrid.pageCapacity(screens.size, aspect, width, height - PAGE_BAR_HEIGHT - STAGE_SPACING,
                                                   STAGE_SPACING.toDouble(), MINIMUM_CELL_WIDTH)
        val pages = (screens.size + perPage - 1) / perPage
        val current = min(page, max(pages - 1, 0))
        // The page follows the device being controlled, such as one chosen from the menu.
        LaunchedEffect(connection.screen?.deviceID, perPage) {
            val index = screens.indexOfFirst { it.deviceID == connection.screen?.deviceID }
            if (index >= 0) page = index / perPage
        }
        val shown = screens.drop(current * perPage).take(perPage)
        Column(verticalArrangement = Arrangement.spacedBy(STAGE_SPACING.dp)) {
            PaneGrid(aspect, STAGE_SPACING.dp, Modifier.weight(1f).fillMaxWidth()) {
                for (screen in shown) {
                    androidx.compose.runtime.key(screen.deviceID) {
                        DevicePane(connection, screen, focused = screen.deviceID == connection.screen?.deviceID)
                    }
                }
            }
            if (pages > 1) {
                PageBar(current, pages, Modifier.align(Alignment.CenterHorizontally)) { target ->
                    page = target
                    // Turning the page controls its first device that shows a picture.
                    val onPage = screens.drop(target * perPage).take(perPage)
                    (onPage.firstOrNull { it.isOpen } ?: onPage.firstOrNull())?.let { connection.focus(it.deviceID) }
                }
            }
        }
    }
}

@Composable
private fun PageBar(page: Int, count: Int, modifier: Modifier = Modifier, turn: (Int) -> Unit) {
    Row(
        modifier.height(PAGE_BAR_HEIGHT.dp).background(Color.White.copy(alpha = 0.09f), CircleShape).padding(horizontal = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(18.dp),
    ) {
        PageButton(Icons.Outlined.ChevronLeft, stringResource(R.string.previous_page), enabled = page > 0) { turn(page - 1) }
        Text(
            "${page + 1} / $count", color = Color.White.copy(alpha = 0.85f), fontSize = 13.sp, fontWeight = FontWeight.SemiBold,
            modifier = Modifier.semantics { contentDescription = string(R.string.page_of, page + 1, count) },
        )
        PageButton(Icons.Outlined.ChevronRight, stringResource(R.string.next_page), enabled = page < count - 1) { turn(page + 1) }
    }
}

@Composable
private fun PageButton(icon: ImageVector, label: String, enabled: Boolean, onClick: () -> Unit) {
    Box(
        Modifier.size(44.dp).clip(CircleShape).clickable(enabled = enabled, onClickLabel = label, onClick = onClick)
            .semantics { contentDescription = label },
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, null, tint = Color.White.copy(alpha = if (enabled) 1f else 0.35f))
    }
}

/**
 * Places the shown devices in the grid that makes them largest, row by row with a short last row
 * centered, and the grid centered in the space. One layout for every count keeps each device's
 * video view, and its decoder, when devices come and go.
 */
@Composable
fun PaneGrid(aspect: Double, spacing: Dp, modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    Layout(content, modifier) { measurables, constraints ->
        val width = constraints.maxWidth
        val height = constraints.maxHeight
        if (measurables.isEmpty()) return@Layout layout(width, height) {}
        val gap = spacing.toPx().toDouble()
        val grid = RemoteGrid.fitting(measurables.size, aspect, width.toDouble(), height.toDouble(), gap)
        val (cellWidth, cellHeight) = grid.cell(width.toDouble(), height.toDouble(), gap, aspect)
        val cell = Constraints.fixed(cellWidth.toInt().coerceAtLeast(0), cellHeight.toInt().coerceAtLeast(0))
        val placeables = measurables.map { it.measure(cell) }
        val rows = (placeables.size + grid.columns - 1) / grid.columns
        val gridHeight = rows * cellHeight + (rows - 1) * gap
        val top = (height - gridHeight) / 2
        layout(width, height) {
            placeables.forEachIndexed { index, placeable ->
                val row = index / grid.columns
                val column = index % grid.columns
                val inRow = min(grid.columns, placeables.size - row * grid.columns)
                val rowWidth = inRow * cellWidth + (inRow - 1) * gap
                val left = (width - rowWidth) / 2
                placeable.place((left + column * (cellWidth + gap)).roundToInt(), (top + row * (cellHeight + gap)).roundToInt())
            }
        }
    }
}

/**
 * One of several devices shown at once, outlined while it receives input. Like an inactive window,
 * the first touch on another device's picture only makes it the one input goes to.
 */
@Composable
fun DevicePane(connection: MacConnection, screen: MacConnection.Screen, focused: Boolean) {
    val video = rememberDeviceVideo(connection, screen.deviceID)
    val hasPicture = screen.isOpen && video.hasPicture && !connection.isDisplayOff(screen.deviceID)
    val shape = RoundedCornerShape(12.dp)
    Box(
        Modifier.fillMaxSize().clip(shape).background(Color.Black)
            .border(if (focused) 2.dp else 1.dp, if (focused) PhoneUseColors.mint else Color.White.copy(alpha = 0.12f), shape)
            .semantics {
                contentDescription = screen.name
                stateDescription = if (focused) string(R.string.controlling) else ""
            },
    ) {
        if (screen.isOpen) {
            DeviceVideoView(connection, video, Modifier.fillMaxSize(), receivesInput = focused, embedded = true,
                            onActivate = { connection.focus(screen.deviceID) })
        }
        if (!hasPicture) {
            // The picture focuses its device on touch; without one, a tap does.
            Box(Modifier.fillMaxSize().background(Color.Black).clickable { connection.focus(screen.deviceID) },
                contentAlignment = Alignment.Center) {
                PaneStatus(connection, screen, video.hasPicture)
            }
        }
        if (hasPicture && connection.audioDeviceID == screen.deviceID) {
            SmallBadge(Icons.AutoMirrored.Outlined.VolumeUp, Modifier.align(Alignment.TopStart).padding(6.dp))
        }
        if (hasPicture && connection.isLocked(screen.deviceID)) {
            LockedBadge(compact = true, modifier = Modifier.align(Alignment.TopEnd).padding(6.dp))
        }
        if (hasPicture) {
            connection.occupant(screen.deviceID)?.let {
                Box(Modifier.align(Alignment.BottomStart).padding(6.dp)) { AgentBadge(it) }
            }
        }
    }
}

@Composable
private fun SmallBadge(icon: ImageVector, modifier: Modifier = Modifier) {
    Box(modifier.size(24.dp).background(Color.Black.copy(alpha = 0.55f), CircleShape), contentAlignment = Alignment.Center) {
        Icon(icon, null, tint = Color.White, modifier = Modifier.size(13.dp))
    }
}

/**
 * A pane's state while it has no picture to show: opening, the device's display off with a way to
 * wake it, or closed with a way to open it again.
 */
@Composable
fun PaneStatus(connection: MacConnection, screen: MacConnection.Screen, receivedPicture: Boolean, compact: Boolean = false) {
    val accent = PhoneUseColors.accentDark
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(if (compact) 4.dp else 8.dp),
        modifier = Modifier.padding(if (compact) 4.dp else 8.dp),
    ) {
        val reason = screen.closedReason
        when {
            connection.state is MacConnection.State.Failed ->
                Icon(Icons.Outlined.DesktopAccessDisabled, null, tint = Color.White.copy(alpha = 0.7f))
            reason != null -> {
                Icon(Icons.Outlined.DesktopAccessDisabled, null, tint = accent, modifier = Modifier.size(if (compact) 18.dp else 24.dp))
                if (!compact) {
                    Text(reason.ifEmpty { stringResource(R.string.closed) }, color = Color.White.copy(alpha = 0.6f),
                         fontSize = 12.sp, maxLines = 3, textAlign = TextAlign.Center)
                    OutlinedButton(onClick = { connection.reopen(screen.deviceID) }) { Text(stringResource(R.string.reopen), color = accent, fontSize = 12.sp) }
                }
            }
            screen.isOpen && connection.isDisplayOff(screen.deviceID) -> {
                Icon(if (connection.isLocked(screen.deviceID)) Icons.Outlined.Lock else Icons.Outlined.NightsStay, null,
                     tint = accent, modifier = Modifier.size(if (compact) 18.dp else 24.dp))
                if (!compact) {
                    Text(stringResource(R.string.screen_off), color = Color.White.copy(alpha = 0.6f), fontSize = 12.sp, maxLines = 1)
                    if (screen.capabilities?.wake == true) {
                        OutlinedButton(onClick = { connection.wake(screen.deviceID) }) { Text(stringResource(R.string.wake_screen), color = accent, fontSize = 12.sp) }
                    }
                }
            }
            else -> {
                if (screen.isOpen && !receivedPicture) WaitForKeyFrame(connection, screen)
                CircularProgressIndicator(Modifier.size(if (compact) 16.dp else 22.dp), color = accent, strokeWidth = 2.dp)
                if (!compact) Text(screen.name, color = Color.White.copy(alpha = 0.6f), fontSize = 12.sp, maxLines = 1)
            }
        }
    }
}

/** A quiet screen may send just one key frame before the view is ready; ask for a fresh one. */
@Composable
private fun WaitForKeyFrame(connection: MacConnection, screen: MacConnection.Screen) {
    LaunchedEffect(screen.deviceID, screen.stream) {
        kotlinx.coroutines.delay(700)
        connection.requestKeyFrame()
    }
}

/** Says a device's lock screen is up, over its picture, as the Mac's preview does. */
@Composable
fun LockedBadge(modifier: Modifier = Modifier, compact: Boolean = false) {
    if (compact) {
        Box(modifier.size(24.dp).background(Color.Black.copy(alpha = 0.55f), CircleShape)
                .semantics { contentDescription = string(R.string.device_locked) },
            contentAlignment = Alignment.Center) {
            Icon(Icons.Outlined.Lock, null, tint = Color.White, modifier = Modifier.size(13.dp))
        }
    } else {
        Row(
            modifier.background(Color.Black.copy(alpha = 0.78f), CircleShape).border(1.dp, Color.White.copy(alpha = 0.28f), CircleShape)
                .padding(horizontal = 12.dp, vertical = 6.dp).semantics { contentDescription = string(R.string.device_locked) },
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Icon(Icons.Outlined.Lock, null, tint = Color.White, modifier = Modifier.size(14.dp))
            Text(stringResource(R.string.device_locked), color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
        }
    }
}

// MARK: Primary stage

private const val PRIMARY_GAP = 8

/**
 * The focused device large, with the others in a strip of live previews, like a video call's
 * speaker view. Tapping a preview swaps it with the large device; only the large one takes input.
 * The strip goes below an upright screen and beside a turned one.
 */
@Composable
fun PrimaryStage(connection: MacConnection, modifier: Modifier = Modifier, main: @Composable () -> Unit) {
    BoxWithConstraints(modifier.padding(4.dp)) {
        val beside = maxWidth > maxHeight
        val thickness = if (beside) (maxWidth * 0.15f).coerceIn(88.dp, 124.dp) else (maxHeight * 0.22f).coerceIn(100.dp, 156.dp)
        Layout(
            content = {
                Box(Modifier.clip(RoundedCornerShape(12.dp))) { main() }
                PreviewStrip(connection, vertical = beside, thickness = thickness)
            },
        ) { measurables, constraints ->
            val width = constraints.maxWidth
            val height = constraints.maxHeight
            val gap = PRIMARY_GAP.dp.roundToPx()
            val strip = if (beside) min(thickness.roundToPx(), width / 2) else min(thickness.roundToPx(), height / 2)
            val mainPlaceable = measurables[0].measure(
                if (beside) Constraints.fixed(max(0, width - strip - gap), height) else Constraints.fixed(width, max(0, height - strip - gap)))
            val stripPlaceable = measurables[1].measure(if (beside) Constraints.fixed(strip, height) else Constraints.fixed(width, strip))
            layout(width, height) {
                mainPlaceable.place(0, 0)
                if (beside) stripPlaceable.place(width - strip, 0) else stripPlaceable.place(0, height - strip)
            }
        }
    }
}

/** The devices beside the large one, scrolling along the strip, centered while they fit. */
@Composable
private fun PreviewStrip(connection: MacConnection, vertical: Boolean, thickness: Dp) {
    val previews = connection.stagePreviews
    val items: @Composable () -> Unit = {
        for (screen in previews) {
            androidx.compose.runtime.key(screen.deviceID) {
                val ratio = connection.tallness(screen.deviceID)
                val size = if (vertical) {
                    val height = (thickness.value * ratio).toFloat().coerceIn(68f, 144f)
                    Modifier.size(thickness, height.dp)
                } else {
                    val width = (thickness.value / ratio).toFloat().coerceIn(56f, thickness.value * 1.8f)
                    Modifier.size(width.dp, thickness)
                }
                StagePreview(connection, screen, size)
            }
        }
    }
    if (vertical) {
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterVertically),
               horizontalAlignment = Alignment.CenterHorizontally) { items() }
    } else {
        Row(Modifier.fillMaxSize().horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
            verticalAlignment = Alignment.CenterVertically) { items() }
    }
}

/** A device beside the large one: its live picture to watch. A tap makes it the large device; it never sends the tap to the device. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun StagePreview(connection: MacConnection, screen: MacConnection.Screen, modifier: Modifier) {
    val video = rememberDeviceVideo(connection, screen.deviceID)
    val hasPicture = screen.isOpen && video.hasPicture && !connection.isDisplayOff(screen.deviceID)
    var menu by remember { mutableStateOf(false) }
    val shape = RoundedCornerShape(10.dp)
    Box(
        modifier.clip(shape).background(Color.Black).border(1.dp, Color.White.copy(alpha = 0.14f), shape)
            .combinedClickable(onClickLabel = stringResource(R.string.make_main_screen), onLongClick = { menu = true }) { connection.focus(screen.deviceID) }
            .semantics { contentDescription = string(R.string.name_preview, screen.name) },
    ) {
        if (screen.isOpen) DeviceVideoView(connection, video, Modifier.fillMaxSize(), interactive = false, embedded = true)
        if (!hasPicture) {
            Box(Modifier.fillMaxSize().background(Color.Black), contentAlignment = Alignment.Center) {
                PaneStatus(connection, screen, video.hasPicture, compact = true)
            }
        }
        DeviceNameLabel(connection, screen, Modifier.align(Alignment.BottomCenter))
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            DropdownMenuItem(text = { Text(stringResource(R.string.make_main_screen)) }, leadingIcon = { Icon(LayoutChoice.PRIMARY.icon, null) },
                             onClick = { menu = false; connection.focus(screen.deviceID) })
            DropdownMenuItem(text = { Text(stringResource(R.string.layout_single)) }, leadingIcon = { Icon(LayoutChoice.FOCUSED.icon, null) },
                             onClick = { menu = false; connection.expand(screen.deviceID) })
            if (screen.closedReason != null) {
                DropdownMenuItem(text = { Text(stringResource(R.string.reopen)) }, leadingIcon = { Icon(Icons.Outlined.Refresh, null) },
                                 onClick = { menu = false; connection.reopen(screen.deviceID) })
            }
            HorizontalDivider()
            DropdownMenuItem(text = { Text(stringResource(R.string.close_named, screen.name)) }, leadingIcon = { Icon(Icons.Outlined.Close, null) },
                             onClick = { menu = false; connection.stopShowing(screen.deviceID) })
        }
    }
}

/** A small picture's name over a shade, with what is going on with its device. */
@Composable
fun DeviceNameLabel(connection: MacConnection, screen: MacConnection.Screen, modifier: Modifier = Modifier) {
    Row(
        modifier.fillMaxWidth().background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.6f))))
            .padding(start = 6.dp, end = 6.dp, top = 12.dp, bottom = 5.dp).heightIn(min = 14.dp),
        horizontalArrangement = Arrangement.spacedBy(3.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        val icon = Modifier.size(11.dp)
        if (connection.isLocked(screen.deviceID)) Icon(Icons.Outlined.Lock, null, tint = Color.White, modifier = icon)
        if (connection.audioDeviceID == screen.deviceID) Icon(Icons.AutoMirrored.Outlined.VolumeUp, null, tint = Color.White, modifier = icon)
        if (connection.occupant(screen.deviceID) != null) Icon(Icons.Outlined.AutoAwesome, null, tint = Color.White, modifier = icon)
        Text(screen.name, color = Color.White, fontSize = 11.sp, fontWeight = FontWeight.SemiBold, maxLines = 1,
             overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false).widthIn(max = 200.dp))
    }
}
