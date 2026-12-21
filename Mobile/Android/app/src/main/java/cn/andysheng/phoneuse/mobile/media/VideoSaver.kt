package cn.andysheng.phoneuse.mobile.media

import android.content.ContentValues
import android.content.Context
import android.os.Environment
import android.provider.MediaStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Saves screen recordings to Movies/PhoneUse, where the gallery finds them, as `ScreenshotSaver`
 * saves screenshots. No permission is needed. The recording's temporary file is deleted either way.
 */
object VideoSaver {
    suspend fun save(context: Context, file: File, deviceName: String): Result<Unit> = withContext(Dispatchers.IO) {
        try {
            runCatching {
                val stamp = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.ROOT).format(Date())
                val safeName = deviceName.replace(Regex("[\\\\/:*?\"<>|]"), "_").take(60)
                val values = ContentValues().apply {
                    put(MediaStore.Video.Media.DISPLAY_NAME, "$safeName $stamp.mp4")
                    put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
                    put(MediaStore.Video.Media.RELATIVE_PATH, "${Environment.DIRECTORY_MOVIES}/PhoneUse")
                    put(MediaStore.Video.Media.IS_PENDING, 1)
                }
                val resolver = context.contentResolver
                val uri = resolver.insert(MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), values)
                    ?: error("无法创建视频")
                try {
                    resolver.openOutputStream(uri)?.use { output -> file.inputStream().use { it.copyTo(output) } }
                        ?: error("无法写入视频")
                    resolver.update(uri, ContentValues().apply { put(MediaStore.Video.Media.IS_PENDING, 0) }, null, null)
                } catch (e: Exception) {
                    resolver.delete(uri, null, null)
                    throw e
                }
                Unit
            }
        } finally {
            file.delete()
        }
    }
}
