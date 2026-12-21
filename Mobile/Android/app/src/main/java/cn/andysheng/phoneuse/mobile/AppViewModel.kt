package cn.andysheng.phoneuse.mobile

import android.app.Application
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import cn.andysheng.phoneuse.mobile.connection.MacConnection
import cn.andysheng.phoneuse.remote.RemoteHost

/** The Mac whose devices are open, which outlives the activity's configuration changes. */
class AppViewModel(application: Application) : AndroidViewModel(application) {
    val store = (application as PhoneUseApplication).store

    var connection by mutableStateOf<MacConnection?>(null)
        private set

    /** Opens a Mac's devices. A new pairing replaces the session even when the Mac's ID is unchanged. */
    fun open(host: RemoteHost) {
        val current = connection
        if (current != null && current.host.hostID == host.hostID && current.host.pairedAt == host.pairedAt) return
        current?.dispose()
        connection = MacConnection(host, store, getApplication())
    }

    fun close() {
        connection?.dispose()
        connection = null
    }

    /** Closes the Mac's page once the Mac is removed. */
    fun hostsChanged() {
        val current = connection ?: return
        if (store.host(current.host.hostID) == null) close()
    }

    override fun onCleared() {
        connection?.dispose()
        connection = null
    }
}
