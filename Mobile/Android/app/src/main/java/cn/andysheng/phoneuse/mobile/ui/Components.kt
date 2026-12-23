package cn.andysheng.phoneuse.mobile.ui

import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowForwardIos
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.outlined.Computer
import androidx.compose.material.icons.outlined.DesktopMac
import androidx.compose.material.icons.outlined.Devices
import androidx.compose.material.icons.outlined.Dns
import androidx.compose.material.icons.outlined.LaptopMac
import androidx.compose.material.icons.outlined.PhoneAndroid
import androidx.compose.material.icons.outlined.PhoneIphone
import androidx.compose.material.icons.outlined.PlayCircle
import androidx.compose.material.icons.outlined.Storage
import androidx.compose.material.icons.outlined.TabletMac
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.ui.theme.PhoneUseColors
import cn.andysheng.phoneuse.remote.RemoteDevice
import cn.andysheng.phoneuse.remote.RemoteMacKind
import cn.andysheng.phoneuse.remote.RemoteOccupant
import cn.andysheng.phoneuse.remote.RemotePlatform
import kotlinx.coroutines.delay

/** Lists keep a readable width on tablets and in landscape, like the iPhone app's. */
const val READABLE_WIDTH = 680

/** Horizontal padding that centers content of `READABLE_WIDTH` in a wide window. */
@Composable
fun centeredPadding(maxWidth: Dp): Dp = maxOf(16.dp, (maxWidth - READABLE_WIDTH.dp) / 2)

val RemoteMacKind?.icon: ImageVector
    get() = when (this) {
        RemoteMacKind.MAC_BOOK -> Icons.Outlined.LaptopMac
        RemoteMacKind.IMAC -> Icons.Outlined.DesktopMac
        RemoteMacKind.MAC_MINI -> Icons.Outlined.Dns
        RemoteMacKind.MAC_STUDIO -> Icons.Outlined.Storage
        RemoteMacKind.MAC_PRO -> Icons.Outlined.Computer
        null -> Icons.Outlined.Devices
    }

val RemoteDevice.icon: ImageVector
    get() = when {
        platform == RemotePlatform.ANDROID -> Icons.Outlined.PhoneAndroid
        isTablet -> Icons.Outlined.TabletMac
        else -> Icons.Outlined.PhoneIphone
    }

/** "iOS 18.2", "iPadOS 18.2" or "Android 15". */
val RemoteDevice.systemName: String
    get() = when {
        platform == RemotePlatform.ANDROID -> "Android"
        productType?.startsWith("iPad") == true -> "iPadOS"
        else -> "iOS"
    }

/** A hardware symbol on a rounded tile, the icon style for Macs and devices alike. */
@Composable
fun HardwareIcon(
    icon: ImageVector,
    modifier: Modifier = Modifier,
    size: Dp = 46.dp,
    dimmed: Boolean = false,
    onDark: Boolean = false,
    badge: Boolean = false,
) {
    val accent = MaterialTheme.colorScheme.primary
    val tint = when {
        onDark -> Color.White
        dimmed -> MaterialTheme.colorScheme.onSurfaceVariant
        else -> accent
    }
    val fill = when {
        onDark -> Color.White.copy(alpha = 0.12f)
        dimmed -> MaterialTheme.colorScheme.surfaceVariant
        else -> accent.copy(alpha = 0.12f)
    }
    Box(modifier.size(size).background(fill, RoundedCornerShape(size * 0.26f)), contentAlignment = Alignment.Center) {
        Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(size * 0.52f))
        if (badge) {
            // A simulator's play badge, as on the iPhone's device symbols.
            Icon(
                Icons.Outlined.PlayCircle, contentDescription = null, tint = tint,
                modifier = Modifier.align(Alignment.BottomEnd).padding(size * 0.06f).size(size * 0.36f)
                    .background(fill.compositeOver(MaterialTheme.colorScheme.surfaceContainerLowest), CircleShape),
            )
        }
    }
}

private fun Color.compositeOver(background: Color): Color {
    val a = alpha + background.alpha * (1 - alpha)
    if (a == 0f) return Color.Transparent
    return Color(
        (red * alpha + background.red * background.alpha * (1 - alpha)) / a,
        (green * alpha + background.green * background.alpha * (1 - alpha)) / a,
        (blue * alpha + background.blue * background.alpha * (1 - alpha)) / a,
        a,
    )
}

@Composable
fun MacIcon(kind: RemoteMacKind?, modifier: Modifier = Modifier, size: Dp = 46.dp, dimmed: Boolean = false, onDark: Boolean = false) {
    HardwareIcon(kind.icon, modifier, size, dimmed, onDark)
}

@Composable
fun DeviceIcon(device: RemoteDevice, modifier: Modifier = Modifier, size: Dp = 46.dp) {
    HardwareIcon(device.icon, modifier, size, dimmed = !device.isReady, badge = device.isVirtual)
}

@Composable
fun PlatformMark(platform: RemotePlatform, modifier: Modifier = Modifier) {
    Icon(
        painterResource(if (platform == RemotePlatform.ANDROID) R.drawable.ic_platform_android else R.drawable.ic_platform_apple),
        contentDescription = null, modifier = modifier.size(14.dp),
    )
}

/** The trailing arrow of a row that opens something. */
@Composable
fun RowChevron() {
    val accent = MaterialTheme.colorScheme.primary
    Box(Modifier.size(30.dp).background(accent.copy(alpha = 0.09f), CircleShape), contentAlignment = Alignment.Center) {
        Icon(Icons.AutoMirrored.Filled.ArrowForwardIos, contentDescription = null, tint = accent, modifier = Modifier.size(12.dp))
    }
}

/** A small rounded label, such as "Shown". */
@Composable
fun Tag(text: String, modifier: Modifier = Modifier) {
    val accent = MaterialTheme.colorScheme.primary
    Text(
        text, style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold, color = accent,
        modifier = modifier.background(accent.copy(alpha = 0.12f), CircleShape).padding(horizontal = 9.dp, vertical = 4.dp),
    )
}

/** A section heading in a list. */
@Composable
fun SectionHeader(text: String, modifier: Modifier = Modifier) {
    Text(
        text, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold,
        modifier = modifier.padding(start = 4.dp, top = 20.dp, bottom = 8.dp),
    )
}

/** Inset grouped rows on a card, like the iPhone app's lists. */
@Composable
fun GroupCard(modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(18.dp),
        color = MaterialTheme.colorScheme.surfaceContainerLowest,
        tonalElevation = 0.dp,
    ) {
        Column { content() }
    }
}

/** The dark gradient card at the top of the Mac and device lists. */
@Composable
fun HeaderCard(modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    Box(
        modifier.fillMaxWidth().background(PhoneUseColors.headerGradient, RoundedCornerShape(22.dp)).padding(20.dp),
    ) { content() }
}

/** A short message over the bottom of the screen. */
@Composable
fun NoticeBar(text: String, modifier: Modifier = Modifier) {
    Surface(
        modifier = modifier.padding(horizontal = 20.dp, vertical = 10.dp).widthIn(max = 500.dp),
        shape = RoundedCornerShape(16.dp),
        color = MaterialTheme.colorScheme.inverseSurface,
        contentColor = MaterialTheme.colorScheme.inverseOnSurface,
        shadowElevation = 6.dp,
    ) {
        Text(
            text, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium, textAlign = TextAlign.Center,
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 11.dp),
        )
    }
}

/** A state over the black remote screen, with an action to get out of it. */
@Composable
fun ScreenStatus(
    title: String,
    modifier: Modifier = Modifier,
    detail: String? = null,
    icon: ImageVector? = null,
    action: Pair<String, () -> Unit>? = null,
) {
    Column(
        modifier.padding(24.dp).widthIn(max = 360.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (icon != null) {
            Icon(icon, contentDescription = null, tint = Color.White.copy(alpha = 0.7f), modifier = Modifier.size(40.dp))
        } else {
            CircularProgressIndicator(color = Color.White, strokeWidth = 3.dp, modifier = Modifier.size(32.dp))
        }
        Text(title, color = Color.White, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
        if (!detail.isNullOrEmpty()) {
            Text(detail, color = Color.White.copy(alpha = 0.7f), style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center)
        }
        if (action != null) {
            Spacer(Modifier.height(4.dp))
            Button(
                onClick = action.second,
                colors = ButtonDefaults.buttonColors(containerColor = PhoneUseColors.mint, contentColor = PhoneUseColors.ink),
            ) { Text(action.first, fontWeight = FontWeight.SemiBold) }
        }
    }
}

// MARK: Agents

private val neutralBrand = RemoteOccupant.Brand(null, 0x5E5E66, 0xFFFFFF, 0x5E5E66, 0xFFFFFF)

private fun rgb(value: Int) = Color(0xFF000000.toInt() or (value and 0xFFFFFF))

/** The agent's brand color, following light or dark appearance. */
@Composable
fun RemoteOccupant.fill(): Color {
    val brand = brand ?: neutralBrand
    return rgb(if (isSystemInDarkTheme()) brand.darkBackground else brand.background)
}

/** Text and symbols drawn on `fill`. */
@Composable
fun RemoteOccupant.onFill(): Color {
    val brand = brand ?: neutralBrand
    return rgb(if (isSystemInDarkTheme()) brand.darkForeground else brand.foreground)
}

/** "In use by Claude Code" while an operation runs, "Recently used by Claude Code" after it. */
val RemoteOccupant.title: String @Composable get() = if (isOperating) stringResource(R.string.in_use_by, name) else stringResource(R.string.recently_used_by, name)

/** "phone-use · Active 8 sec ago", or "phone-use · Operation in progress" while an operation runs. */
@Composable
fun RemoteOccupant.status(now: Long): String =
    listOfNotNull(detail, if (isOperating) stringResource(R.string.operation_in_progress) else stringResource(R.string.active_ago, ago(lastActive, now))).joinToString(" · ")

/** "just now", "8 sec ago", "3 min ago". The Mac's clock may run slightly ahead, so the future reads as now. */
@Composable
fun ago(date: Long, now: Long): String {
    val seconds = maxOf(0L, (now - date) / 1000)
    return when {
        seconds < 3 -> stringResource(R.string.just_now)
        seconds < 60 -> stringResource(R.string.seconds_ago, seconds)
        seconds < 3600 -> stringResource(R.string.minutes_ago, seconds / 60)
        else -> stringResource(R.string.hours_ago, seconds / 3600)
    }
}

/** The current time, updated every second while shown. */
@Composable
fun rememberNow(): Long {
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(Unit) {
        while (true) {
            delay(1000 - System.currentTimeMillis() % 1000)
            now = System.currentTimeMillis()
        }
    }
    return now
}

/** The agent's name on a solid label in its brand color. */
@Composable
fun AgentBadge(occupant: RemoteOccupant) {
    Row(
        Modifier.background(occupant.fill(), CircleShape).border(0.75.dp, Brush.verticalGradient(listOf(Color.White.copy(alpha = 0.22f), Color.Transparent)), CircleShape)
            .padding(start = 7.dp, end = 8.dp, top = 3.dp, bottom = 3.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Icon(Icons.Filled.AutoAwesome, contentDescription = null, tint = occupant.onFill(), modifier = Modifier.size(10.dp))
        Text(occupant.name, color = occupant.onFill(), style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold, maxLines = 1)
    }
}

/** A device row's line saying which agent uses the device, for which project, and how recently. */
@Composable
fun AgentTag(occupant: RemoteOccupant, modifier: Modifier = Modifier) {
    val now = rememberNow()
    Row(modifier, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        AgentBadge(occupant)
        Text(
            if (occupant.isOperating) stringResource(R.string.in_use) else ago(occupant.lastActive, now),
            style = MaterialTheme.typography.bodySmall,
            color = if (occupant.isOperating) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 1,
        )
        occupant.detail?.let {
            Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
        }
    }
}

/** Floats over the device's picture while an agent uses it. */
@Composable
fun AgentBanner(occupant: RemoteOccupant, modifier: Modifier = Modifier) {
    val now = rememberNow()
    val ring = if (occupant.isOperating) {
        val transition = rememberInfiniteTransition(label = "agent")
        transition.animateFloat(0.15f, 0.9f, infiniteRepeatable(tween(800), RepeatMode.Reverse), label = "ring").value
    } else 0f
    Row(
        modifier.background(Color.Black.copy(alpha = 0.55f), CircleShape).border(0.5.dp, Color.White.copy(alpha = 0.12f), CircleShape)
            .padding(start = 5.dp, end = 14.dp, top = 5.dp, bottom = 5.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(9.dp),
    ) {
        val fill = occupant.fill()
        Box(contentAlignment = Alignment.Center) {
            if (occupant.isOperating) Box(Modifier.size(34.dp).alpha(ring).border(2.dp, fill, CircleShape))
            Box(Modifier.size(28.dp).background(fill, CircleShape), contentAlignment = Alignment.Center) {
                Icon(Icons.Filled.AutoAwesome, contentDescription = null, tint = occupant.onFill(), modifier = Modifier.size(13.dp))
            }
        }
        Column {
            Text(occupant.title, color = Color.White, style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold, maxLines = 1)
            Text(occupant.status(now), color = Color.White.copy(alpha = 0.7f), style = MaterialTheme.typography.labelSmall, maxLines = 1)
        }
    }
}

/** Content kept to a readable width in a wide window; `content` gets the side margin. */
@Composable
fun ReadableColumn(modifier: Modifier = Modifier, content: @Composable (Dp) -> Unit) {
    BoxWithConstraints(modifier) {
        content(centeredPadding(maxWidth))
    }
}
