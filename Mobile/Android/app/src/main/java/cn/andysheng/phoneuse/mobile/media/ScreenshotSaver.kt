package cn.andysheng.phoneuse.mobile.media

import android.content.ContentValues
import android.content.Context
import android.os.Environment
import android.provider.MediaStore
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.string
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** Saves device screenshots to Pictures/PhoneUse, where the gallery finds them. No permission is needed. */
object ScreenshotSaver {
    suspend fun save(context: Context, png: ByteArray, deviceName: String): Result<Unit> = withContext(Dispatchers.IO) {
        runCatching {
            val stamp = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.ROOT).format(Date())
            val safeName = deviceName.replace(Regex("[\\\\/:*?\"<>|]"), "_").take(60)
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, "$safeName $stamp.png")
                put(MediaStore.Images.Media.MIME_TYPE, "image/png")
                put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/PhoneUse")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val resolver = context.contentResolver
            val uri = resolver.insert(MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), values)
                ?: error(string(R.string.image_not_created))
            try {
                resolver.openOutputStream(uri)?.use { it.write(png) } ?: error(string(R.string.image_not_written))
                resolver.update(uri, ContentValues().apply { put(MediaStore.Images.Media.IS_PENDING, 0) }, null, null)
            } catch (e: Exception) {
                resolver.delete(uri, null, null)
                throw e
            }
            Unit
        }
    }
}
