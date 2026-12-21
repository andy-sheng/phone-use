package cn.andysheng.phoneuse.mobile.ui

import android.app.PictureInPictureParams
import android.content.pm.PackageManager
import android.os.Build
import android.util.Rational
import androidx.activity.ComponentActivity
import androidx.activity.compose.LocalActivity
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.core.app.PictureInPictureModeChangedInfo
import androidx.core.util.Consumer

/**
 * The device's picture in a window of its own over other apps, as Picture in Picture on the
 * iPhone: entered from the remote screen's button, or on its own when the user leaves the app with
 * one device shown. Android shows the whole activity in the window; the remote screen draws only
 * the picture while it is active.
 */
@Stable
class PictureInPicture internal constructor(private val activity: ComponentActivity?) {
    var isActive by mutableStateOf(activity?.isInPictureInPictureMode == true)
        internal set

    val isPossible: Boolean =
        activity?.packageManager?.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE) == true

    /** Whether leaving the app moves the picture into the window, and the picture's width / height. */
    private var startsAutomatically = false
    private var aspect = Rational(9, 19)

    /** Keeps the window's shape and whether leaving the app opens it up to date. */
    fun update(startsAutomatically: Boolean, width: Int, height: Int) {
        val activity = activity ?: return
        if (!isPossible) return
        if (width > 0 && height > 0) aspect = clamped(width, height)
        this.startsAutomatically = startsAutomatically
        runCatching { activity.setPictureInPictureParams(params()) }
    }

    fun enter() {
        val activity = activity ?: return
        if (!isPossible || isActive) return
        runCatching { activity.enterPictureInPictureMode(params()) }
    }

    /** Before Android 12 the app enters the window itself as the user leaves. */
    internal fun userLeaving() {
        if (startsAutomatically && Build.VERSION.SDK_INT < Build.VERSION_CODES.S) enter()
    }

    private fun params(): PictureInPictureParams = PictureInPictureParams.Builder().setAspectRatio(aspect).apply {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            setAutoEnterEnabled(startsAutomatically)
            setSeamlessResizeEnabled(false)
        }
    }.build()

    private companion object {
        /** Android takes ratios between 1 : 2.39 and 2.39 : 1. */
        fun clamped(width: Int, height: Int): Rational {
            val ratio = width.toDouble() / height
            return when {
                ratio < 1 / 2.39 -> Rational(100, 239)
                ratio > 2.39 -> Rational(239, 100)
                else -> Rational(width, height)
            }
        }
    }
}

/** The activity's Picture in Picture window, following the system as it opens and closes. */
@Composable
fun rememberPictureInPicture(): PictureInPicture {
    val activity = LocalActivity.current as? ComponentActivity
    val pictureInPicture = remember(activity) { PictureInPicture(activity) }
    DisposableEffect(activity) {
        val listener = Consumer<PictureInPictureModeChangedInfo> { pictureInPicture.isActive = it.isInPictureInPictureMode }
        activity?.addOnPictureInPictureModeChangedListener(listener)
        val leaving = Runnable { pictureInPicture.userLeaving() }
        activity?.addOnUserLeaveHintListener(leaving)
        onDispose {
            activity?.removeOnPictureInPictureModeChangedListener(listener)
            activity?.removeOnUserLeaveHintListener(leaving)
            pictureInPicture.update(startsAutomatically = false, width = 0, height = 0)
        }
    }
    return pictureInPicture
}
