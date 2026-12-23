package cn.andysheng.phoneuse.mobile.data

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.annotation.RequiresApi
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.remote.RemoteEndpoint
import cn.andysheng.phoneuse.remote.RemoteTransport.unescapeServiceName as unescape
import cn.andysheng.phoneuse.remote.RemoteMacKind
import cn.andysheng.phoneuse.remote.RemotePairing
import cn.andysheng.phoneuse.remote.RemoteTransport
import java.net.Inet4Address
import java.net.InetAddress
import java.util.concurrent.Executor

/** A Mac with PhoneUse remote access on the local network. */
data class NearbyMac(
    val name: String,
    /** Null for a Mac whose PhoneUse is too old to pair. */
    val hostID: String?,
    /** The Mac's model (see `RemoteMacKind`); null from older Macs. */
    val model: String?,
    /** Whether the Mac currently shows a pairing code. */
    val pairingOpen: Boolean,
    /** Where the service answers; null until resolved. */
    val endpoint: RemoteEndpoint?,
) {
    val id: String get() = hostID ?: name
    val kind: RemoteMacKind? get() = RemoteMacKind.of(model, name)
}

/**
 * Browses Bonjour for `_phoneuse._tcp` with Android's NSD and resolves each Mac's address and TXT
 * record. Android 14 and later follow TXT changes, such as a Mac opening its pairing window;
 * earlier versions resolve once per discovery.
 */
class NearbyBrowser(
    context: Context,
    private val onChange: (List<NearbyMac>) -> Unit,
    private val onError: (String?) -> Unit,
) {
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private val mainExecutor = Executor { main.post(it) }

    private var discovery: NsdManager.DiscoveryListener? = null
    /** Services seen, by name, with what resolving them told. */
    private val found = LinkedHashMap<String, NearbyMac>()
    private val callbacks = HashMap<String, Any>()
    // Before Android 14 NSD resolves one service at a time.
    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false

    val isRunning: Boolean get() = discovery != null

    fun start() {
        if (discovery != null) return
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) = main.post { if (discovery === this) onError(null) }.let {}
            override fun onDiscoveryStopped(serviceType: String) = Unit
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) = main.post {
                if (discovery !== this) return@post
                discovery = null
                onError(string(R.string.discovery_failed_with_code, errorCode))
            }.let {}
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
            override fun onServiceFound(info: NsdServiceInfo) = main.post { if (discovery === this) found(info) }.let {}
            override fun onServiceLost(info: NsdServiceInfo) = main.post { if (discovery === this) lost(info.serviceName) }.let {}
        }
        discovery = listener
        try {
            nsd.discoverServices(RemoteTransport.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (e: Exception) {
            discovery = null
            onError(string(R.string.discovery_failed, e.message ?: e.javaClass.simpleName))
        }
    }

    /** Stops browsing. `keepResults` leaves the Macs found so far, for a fresh browse to refresh. */
    fun stop(keepResults: Boolean = false) {
        discovery?.let { runCatching { nsd.stopServiceDiscovery(it) } }
        discovery = null
        for (callback in callbacks.values) unregister(callback)
        callbacks.clear()
        resolveQueue.clear()
        resolving = false
        if (!keepResults) {
            found.clear()
            publish()
        }
    }

    private fun found(info: NsdServiceInfo) {
        val name = unescape(info.serviceName)
        if (name !in found) found[name] = NearbyMac(name, null, null, pairingOpen = false, endpoint = null)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) follow(info, name) else enqueueResolve(info)
        publish()
    }

    private fun lost(serviceName: String) {
        val name = unescape(serviceName)
        found.remove(name)
        callbacks.remove(name)?.let(::unregister)
        publish()
    }

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    private fun follow(info: NsdServiceInfo, name: String) {
        if (name in callbacks) return
        val callback = object : NsdManager.ServiceInfoCallback {
            override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) = main.post {
                callbacks.remove(name)
                enqueueResolve(info)
            }.let {}
            override fun onServiceUpdated(updated: NsdServiceInfo) = main.post {
                if (callbacks[name] === this) resolved(name, updated, updated.hostAddresses)
            }.let {}
            override fun onServiceLost() = Unit
            override fun onServiceInfoCallbackUnregistered() = Unit
        }
        callbacks[name] = callback
        try {
            nsd.registerServiceInfoCallback(info, mainExecutor, callback)
        } catch (e: Exception) {
            callbacks.remove(name)
            enqueueResolve(info)
        }
    }

    private fun unregister(callback: Any) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE && callback is NsdManager.ServiceInfoCallback) {
            runCatching { nsd.unregisterServiceInfoCallback(callback) }
        }
    }

    private fun enqueueResolve(info: NsdServiceInfo) {
        resolveQueue.removeAll { it.serviceName == info.serviceName }
        resolveQueue.addLast(info)
        resolveNext()
    }

    @Suppress("DEPRECATION")
    private fun resolveNext() {
        if (resolving) return
        val info = resolveQueue.removeFirstOrNull() ?: return
        resolving = true
        val listener = object : NsdManager.ResolveListener {
            override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = main.post {
                resolving = false
                resolveNext()
            }.let {}
            override fun onServiceResolved(serviceInfo: NsdServiceInfo) = main.post {
                resolving = false
                resolved(unescape(serviceInfo.serviceName), serviceInfo, listOfNotNull(serviceInfo.host))
                resolveNext()
            }.let {}
        }
        try {
            nsd.resolveService(info, listener)
        } catch (e: Exception) {
            resolving = false
        }
    }

    private fun resolved(name: String, info: NsdServiceInfo, addresses: List<InetAddress>) {
        if (name !in found) return
        val txt = info.attributes.mapValues { (_, value) -> value?.toString(Charsets.UTF_8) }
        // IPv4 first: a link-local IPv6 address needs its interface, which a later connection may not have.
        val address = addresses.firstOrNull { it is Inet4Address } ?: addresses.firstOrNull()
        val endpoint = address?.hostAddress?.takeIf { info.port > 0 }?.let { RemoteEndpoint(it, info.port) }
        found[name] = NearbyMac(
            name = name,
            hostID = txt[RemoteTransport.HOST_TXT_KEY]?.takeIf { it.isNotEmpty() },
            model = RemoteMacKind.cleanModel(txt[RemoteTransport.MODEL_TXT_KEY]),
            pairingOpen = txt[RemotePairing.TXT_KEY] == "1",
            endpoint = endpoint ?: found[name]?.endpoint,
        )
        publish()
    }

    private fun publish() {
        onChange(found.values.sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.name }))
    }
}
