package cn.andysheng.phoneuse.mobile.ui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color

/** The iPhone app's colors (`MobileTheme`), so both front ends look like one product. */
object PhoneUseColors {
    val ink = Color(0xFF0B2126)
    val mint = Color(0xFFA6F7DB)
    val accentLight = Color(0xFF00665C)
    val accentDark = Color(0xFF63E0C7)
    val headerGradient = Brush.linearGradient(listOf(ink, Color(0xFF124042)))
    val screenBackground = Color(0xFF090909)
}

private val Light = lightColorScheme(
    primary = PhoneUseColors.accentLight,
    onPrimary = Color.White,
    primaryContainer = Color(0xFFC7F2E7),
    onPrimaryContainer = Color(0xFF00201B),
    secondary = Color(0xFF4A635D),
    secondaryContainer = Color(0xFFCCE8E0),
    onSecondaryContainer = Color(0xFF05201A),
    tertiary = Color(0xFF436278),
    background = Color(0xFFF4F7F6),
    onBackground = Color(0xFF171D1B),
    surface = Color(0xFFF4F7F6),
    onSurface = Color(0xFF171D1B),
    surfaceVariant = Color(0xFFDBE5E1),
    onSurfaceVariant = Color(0xFF3F4946),
    surfaceContainerLowest = Color.White,
    surfaceContainerLow = Color(0xFFFFFFFF),
    surfaceContainer = Color(0xFFEDF2F0),
    surfaceContainerHigh = Color(0xFFE6ECEA),
    surfaceContainerHighest = Color(0xFFE0E6E4),
    outline = Color(0xFF6F7976),
    outlineVariant = Color(0xFFBFC9C5),
    error = Color(0xFFBA1A1A),
)

private val Dark = darkColorScheme(
    primary = PhoneUseColors.accentDark,
    onPrimary = Color(0xFF00382F),
    primaryContainer = Color(0xFF005046),
    onPrimaryContainer = Color(0xFFA6F7DB),
    secondary = Color(0xFFB1CCC4),
    secondaryContainer = Color(0xFF334B45),
    onSecondaryContainer = Color(0xFFCCE8E0),
    tertiary = Color(0xFFABCAE4),
    background = Color(0xFF0F1513),
    onBackground = Color(0xFFDEE4E1),
    surface = Color(0xFF0F1513),
    onSurface = Color(0xFFDEE4E1),
    surfaceVariant = Color(0xFF3F4946),
    onSurfaceVariant = Color(0xFFBFC9C5),
    surfaceContainerLowest = Color(0xFF0A0F0E),
    surfaceContainerLow = Color(0xFF171D1B),
    surfaceContainer = Color(0xFF1B211F),
    surfaceContainerHigh = Color(0xFF252B2A),
    surfaceContainerHighest = Color(0xFF303634),
    outline = Color(0xFF899390),
    outlineVariant = Color(0xFF3F4946),
    error = Color(0xFFFFB4AB),
)

@Composable
fun PhoneUseTheme(dark: Boolean = isSystemInDarkTheme(), content: @Composable () -> Unit) {
    MaterialTheme(colorScheme = if (dark) Dark else Light, content = content)
}
