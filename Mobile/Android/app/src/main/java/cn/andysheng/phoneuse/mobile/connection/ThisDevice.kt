package cn.andysheng.phoneuse.mobile.connection

import android.os.Build
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.remote.RemoteDevice
import cn.andysheng.phoneuse.remote.RemotePlatform

/**
 * The phone this app runs on, as Macs list it among their devices. A Mac names an Android phone by
 * its ADB serial, which apps cannot read, so the phone is known by its model and Android version.
 * Its picture can show here, but a touch on it would land on this screen and come back as another
 * touch.
 */
object ThisDevice {
    /** How messages name this phone or tablet. */
    val name: String get() = string(R.string.this_phone)

    fun isThis(device: RemoteDevice): Boolean =
        device.platform == RemotePlatform.ANDROID && !device.isVirtual &&
            device.productType?.let { sameModel(it, Build.MODEL) } == true &&
            (device.osVersion == null || device.osVersion == Build.VERSION.RELEASE)

    /** `adb devices -l` writes the model with underscores for spaces, such as `Pixel_8`. */
    internal fun sameModel(listed: String, model: String): Boolean =
        listed.replace('_', ' ').trim().equals(model.replace('_', ' ').trim(), ignoreCase = true)
}
