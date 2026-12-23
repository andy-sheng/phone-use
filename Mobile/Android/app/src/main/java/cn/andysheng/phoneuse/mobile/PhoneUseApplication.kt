package cn.andysheng.phoneuse.mobile

import android.app.Application
import cn.andysheng.phoneuse.mobile.data.HostStore

/** Holds the paired Macs for the whole process, as the iPhone app's `HostStore` environment object. */
class PhoneUseApplication : Application() {
    val store: HostStore by lazy { HostStore(this) }

    override fun onCreate() {
        super.onCreate()
        Strings.lookup = { id, arguments -> getString(id, *arguments) }
    }
}
