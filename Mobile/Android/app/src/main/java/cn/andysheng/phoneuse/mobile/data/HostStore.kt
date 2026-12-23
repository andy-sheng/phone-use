package cn.andysheng.phoneuse.mobile.data

import android.content.Context
import android.os.Build
import android.provider.Settings
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.edit
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.remote.RemoteAddress
import cn.andysheng.phoneuse.remote.RemoteClient
import cn.andysheng.phoneuse.remote.RemoteClientIdentity
import cn.andysheng.phoneuse.remote.RemoteEndpoint
import cn.andysheng.phoneuse.remote.RemoteError
import cn.andysheng.phoneuse.remote.RemoteHost
import cn.andysheng.phoneuse.remote.RemoteSession
import java.io.File
import java.util.UUID
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject

/**
 * Paired Macs, this device's identity, and Macs found nearby over Bonjour, as `HostStore` on the
 * iPhone. Host details are kept in a file, each host's key in the `KeyVault`. State is read by
 * Compose and changed on the main thread.
 */
class HostStore(context: Context) {
    private val preferences = context.getSharedPreferences("phoneuse", Context.MODE_PRIVATE)
    private val vault = KeyVault(context)
    private val file = File(context.filesDir, "hosts.json")
    private val browser = NearbyBrowser(context, onChange = { nearby = it }, onError = { browseError = it })

    val identity: RemoteClientIdentity = RemoteClientIdentity(
        clientID = preferences.getString("clientID", null) ?: UUID.randomUUID().toString().lowercase().also {
            preferences.edit { putString("clientID", it) }
        },
        clientName = deviceName(context),
    )

    var hosts by mutableStateOf(load())
        private set
    var nearby by mutableStateOf(emptyList<NearbyMac>())
        private set
    var browseError by mutableStateOf<String?>(null)
        private set
    var saveError by mutableStateOf<String?>(null)
        private set

    /** The address typed last, offered again for the next pairing. */
    var lastEnteredAddress: String
        get() = preferences.getString("enteredAddress", "") ?: ""
        set(value) = preferences.edit { putString("enteredAddress", value) }

    // MARK: Discovery

    fun startBrowsing() = browser.start()

    /** Starts a fresh browse while keeping the current results. */
    fun restartBrowsing() {
        browser.stop(keepResults = true)
        browseError = null
        browser.start()
    }

    fun stopBrowsing() = browser.stop(keepResults = true)

    fun nearby(host: RemoteHost): NearbyMac? = nearby.firstOrNull { it.hostID == host.hostID }

    val unpairedNearby: List<NearbyMac>
        get() = nearby.filter { mac -> hosts.none { it.hostID == mac.hostID } }

    fun host(id: String): RemoteHost? = hosts.firstOrNull { it.hostID == id }

    // MARK: Pairing

    suspend fun pair(mac: NearbyMac, code: String): RemoteHost {
        val hostID = mac.hostID ?: throw RemoteError.Rejected(string(R.string.mac_too_old))
        val endpoint = mac.endpoint ?: nearby.firstOrNull { it.hostID == hostID }?.endpoint
            ?: throw RemoteError.Rejected(string(R.string.mac_address_not_found))
        val result = RemoteClient.pair(code, hostID, identity, listOf(endpoint))
        return add(result.host.copy(enteredAddress = host(result.host.hostID)?.enteredAddress), result.key)
    }

    /**
     * Pairs with whichever Mac answers at an address the user typed, for a Mac that Bonjour does
     * not reach (another subnet, a VPN, a forwarded port). The address is remembered.
     */
    suspend fun pair(address: RemoteAddress, code: String): RemoteHost {
        val endpoint = RemoteClient.endpoint(address) ?: throw RemoteError.Rejected(
            string(R.string.address_needs_port))
        val result = RemoteClient.pair(code, null, identity, listOf(endpoint))
        // The Mac's own port follows the Mac when it changes; another port is a forwarded one.
        val entered = RemoteAddress(address.host, if (address.port == result.host.port) null else address.port)
        return add(result.host.copy(enteredAddress = entered), result.key)
    }

    private fun add(host: RemoteHost, key: ByteArray): RemoteHost {
        vault.setKey(key, host.hostID)
        hosts = hosts.filter { it.hostID != host.hostID } + host
        save()
        return host
    }

    fun remove(host: RemoteHost) {
        vault.removeKey(host.hostID)
        hosts = hosts.filter { it.hostID != host.hostID }
        save()
    }

    /**
     * Connects over Bonjour when the Mac is nearby and to the entered and saved addresses (LAN or
     * VPN) at the same time. The Mac's current name, port and addresses replace the saved ones.
     */
    suspend fun connect(requested: RemoteHost): RemoteSession {
        val host = host(requested.hostID) ?: requested
        val key = vault.key(host.hostID) ?: throw RemoteError.Rejected(string(R.string.pairing_not_found))
        val session = RemoteClient.connect(host, key, identity, networkEndpoints(host))
        if (session.host != host && hosts.any { it.hostID == host.hostID }) {
            hosts = hosts.map { if (it.hostID == host.hostID) session.host else it }
            save()
        }
        return session
    }

    private suspend fun networkEndpoints(host: RemoteHost): List<RemoteEndpoint> {
        if (nearby(host)?.endpoint == null) {
            // Look again briefly: the Mac may have come back since the browser last saw it.
            restartBrowsing()
            repeat(15) {
                if (nearby(host)?.endpoint != null) return@repeat
                delay(100)
            }
        }
        return RemoteClient.endpoints(host.port, host.addresses, host.enteredAddress, nearby(host)?.endpoint)
    }

    // MARK: Persistence

    fun save() {
        try {
            val array = JSONArray()
            for (host in hosts) {
                array.put(JSONObject().apply {
                    put("hostID", host.hostID)
                    put("hostName", host.hostName)
                    host.hostModel?.let { put("hostModel", it) }
                    put("port", host.port)
                    put("addresses", JSONArray(host.addresses))
                    host.enteredAddress?.let { address ->
                        put("enteredAddress", JSONObject().apply {
                            put("host", address.host)
                            address.port?.let { put("port", it) }
                        })
                    }
                    put("pairedAt", host.pairedAt)
                })
            }
            val temporary = File(file.parentFile, "${file.name}.tmp")
            temporary.writeText(array.toString())
            if (!temporary.renameTo(file)) throw IllegalStateException(string(R.string.file_not_replaced, file.name))
            saveError = null
        } catch (e: Exception) {
            saveError = string(R.string.pairing_save_failed, e.message ?: e.javaClass.simpleName)
        }
    }

    private fun load(): List<RemoteHost> = try {
        if (!file.exists()) emptyList() else {
            val array = JSONArray(file.readText())
            (0 until array.length()).map { index ->
                val json = array.getJSONObject(index)
                val addresses = json.optJSONArray("addresses")
                RemoteHost(
                    hostID = json.getString("hostID"),
                    hostName = json.getString("hostName"),
                    hostModel = json.optString("hostModel").takeIf { json.has("hostModel") },
                    port = json.getInt("port"),
                    addresses = addresses?.let { list -> (0 until list.length()).map(list::getString) } ?: emptyList(),
                    enteredAddress = json.optJSONObject("enteredAddress")?.let {
                        RemoteAddress(it.getString("host"), if (it.has("port")) it.getInt("port") else null)
                    },
                    pairedAt = json.optLong("pairedAt", System.currentTimeMillis()),
                )
            }
        }
    } catch (e: Exception) {
        emptyList()
    }

    private companion object {
        /** How Macs list this device among their remote clients. */
        fun deviceName(context: Context): String =
            Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)?.takeIf { it.isNotBlank() }
                ?: listOf(Build.MANUFACTURER.replaceFirstChar(Char::uppercase), Build.MODEL).distinct().joinToString(" ")
    }
}
