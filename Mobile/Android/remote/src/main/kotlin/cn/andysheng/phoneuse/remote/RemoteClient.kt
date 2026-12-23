package cn.andysheng.phoneuse.remote

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import java.net.Socket
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/** Who this client is to the Mac. The ID is generated once per installation. */
data class RemoteClientIdentity(val clientID: String, val clientName: String)

/** A Mac this client paired with, and the long-term key it shares with it. */
class RemotePairingResult(val host: RemoteHost, val key: ByteArray)

/** Connecting and pairing from the client side, as `RemoteClient` in PhoneUseRemote. */
object RemoteClient {
    private const val HANDSHAKE_TIMEOUT_MILLIS = 8_000
    const val CONNECT_TIMEOUT_MILLIS = 6_000L
    val FORGOTTEN_MESSAGE get() = localized("This Mac no longer accepts this device. Remove it, then pair again", "这台 Mac 已不再接受本机，请移除后重新配对")
    val WRONG_CODE_MESSAGE get() = localized("The pairing code is wrong, or pairing on the Mac has ended", "配对码不正确，或 Mac 上的配对已结束")

    /**
     * Endpoints for a host: any Bonjour endpoint first, then the address the user entered, then
     * the addresses the Mac advertised.
     */
    fun endpoints(port: Int, addresses: List<String>, entered: RemoteAddress? = null,
                  service: RemoteEndpoint? = null): List<RemoteEndpoint> {
        val targets = ArrayList<RemoteEndpoint>()
        service?.let(targets::add)
        entered?.let { targets.add(RemoteEndpoint(it.host, it.port ?: port)) }
        for (address in addresses) {
            val endpoint = RemoteEndpoint(address, port)
            if (endpoint !in targets) targets.add(endpoint)
        }
        return targets.filter { it.port in 1..65535 }
    }

    /** A direct endpoint for an address with a port. */
    fun endpoint(address: RemoteAddress): RemoteEndpoint? = address.port?.takeIf { it in 1..65535 }?.let { RemoteEndpoint(address.host, it) }

    /**
     * Pairs with a Mac using the code it shows, returning the host and this client's long-term key.
     * `hostID` is the Mac found over Bonjour; null pairs with whichever Mac answers at an entered address.
     */
    suspend fun pair(code: String, hostID: String?, identity: RemoteClientIdentity,
                     endpoints: List<RemoteEndpoint>): RemotePairingResult {
        if (!RemotePairing.isValidCode(code)) throw RemoteError.Rejected(localized("Enter the 4 digits shown on the Mac", "请输入 Mac 上显示的 4 位数字"))
        val pairingKey = RemotePairing.key(code, hostID)
        val pairingIdentity = if (hostID == null) RemotePairing.DIRECT_IDENTITY else RemotePairing.IDENTITY
        val connection = try {
            connectFirst(endpoints, RemotePreSharedKey(pairingIdentity, pairingKey))
        } catch (e: RemoteError) {
            if (e.isHandshakeFailure) throw RemoteError.Rejected(WRONG_CODE_MESSAGE)
            throw e
        }
        try {
            val challenge = challenge(connection, hostID)
            val exchange = RemotePairing.Exchange()
            blocking(connection::close) {
                connection.sendJson(ClientMessage.Pair(
                    identity.clientID, identity.clientName, exchange.publicKey,
                    RemoteProof.make(pairingKey, challenge.nonce, identity.clientID)))
            }
            when (val message = serverMessage(connection)) {
                is ServerMessage.Paired -> {
                    if (message.hostID != challenge.hostID || !RemotePairing.isIdentifier(message.hostID) || message.port !in 1..65535 ||
                        message.addresses.size > 16 || !message.addresses.all(RemotePairing::isAddress)) {
                        throw RemoteError.ProtocolViolation(localized("invalid pairing result", "配对结果无效"))
                    }
                    val key = exchange.clientKey(message.publicKey, challenge.nonce, identity.clientID)
                    val host = RemoteHost(message.hostID, message.hostName, RemoteMacKind.cleanModel(message.hostModel),
                                          message.port, message.addresses)
                    return RemotePairingResult(host, key)
                }
                is ServerMessage.Error -> throw RemoteError.Rejected(message.message)
                else -> throw RemoteError.ProtocolViolation(localized("unexpected message while pairing", "配对时收到意外消息"))
            }
        } finally {
            connection.close()
        }
    }

    /** Opens an authenticated session with a paired host. */
    suspend fun connect(host: RemoteHost, key: ByteArray, identity: RemoteClientIdentity,
                        endpoints: List<RemoteEndpoint>): RemoteSession {
        val connection = try {
            connectFirst(endpoints, RemotePreSharedKey(identity.clientID, key))
        } catch (e: RemoteError) {
            if (e.isHandshakeFailure) throw RemoteError.Rejected(FORGOTTEN_MESSAGE)
            throw e
        }
        try {
            val challenge = challenge(connection, host.hostID)
            blocking(connection::close) {
                connection.sendJson(ClientMessage.Hello(identity.clientID,
                    RemoteProof.make(key, challenge.nonce, identity.clientID), identity.clientName))
            }
            when (val message = serverMessage(connection)) {
                is ServerMessage.Welcome -> {
                    val updated = host.updated(message.hostName.ifEmpty { challenge.hostName }, message.port,
                                               message.addresses, message.hostModel)
                    return RemoteSession(connection, updated, message.features.toSet()).also { it.start() }
                }
                is ServerMessage.Error -> throw RemoteError.Rejected(message.message)
                else -> throw RemoteError.ProtocolViolation(localized("unexpected message while connecting", "连接时收到意外消息"))
            }
        } catch (e: Throwable) {
            connection.close()
            throw e
        }
    }

    /** The Mac's nonce, name and ID. A Mac other than `hostID` is refused; null accepts any. */
    private suspend fun challenge(connection: RemoteMessageConnection, hostID: String?): ServerMessage.Challenge {
        val challenge = serverMessage(connection) as? ServerMessage.Challenge
            ?: throw RemoteError.ProtocolViolation(localized("missing handshake data", "缺少握手信息"))
        if (hostID != null && challenge.hostID != hostID) throw RemoteError.Rejected(localized("Connected to a different Mac. Pair again", "连接到了另一台 Mac，请重新配对"))
        if (challenge.protocolVersion != REMOTE_PROTOCOL_VERSION) {
            throw RemoteError.Rejected(if (challenge.protocolVersion > REMOTE_PROTOCOL_VERSION) localized("PhoneUse on the Mac is newer. Update PhoneUse on this device", "Mac 上的 PhoneUse 较新，请更新本机的 PhoneUse")
                                       else localized("Update PhoneUse on the Mac", "请更新 Mac 上的 PhoneUse"))
        }
        if (challenge.nonce.size < 16) throw RemoteError.ProtocolViolation(localized("invalid handshake data", "握手信息无效"))
        return challenge
    }

    private suspend fun serverMessage(connection: RemoteMessageConnection): ServerMessage {
        val message = blocking(connection::close) { connection.receive(HANDSHAKE_TIMEOUT_MILLIS) }
        val data = (message as? RemoteMessageConnection.Message.Json)?.data
            ?: throw RemoteError.ProtocolViolation(localized("binary data during the handshake", "握手时收到二进制数据"))
        return ServerMessage.decode(data) ?: throw RemoteError.ProtocolViolation(localized("unknown message during the handshake", "握手时收到未知消息"))
    }

    /**
     * Tries every endpoint at once and keeps the first that completes the TLS handshake.
     * A failed handshake outranks other errors: it says the key is wrong, not that the Mac is away.
     */
    suspend fun connectFirst(endpoints: List<RemoteEndpoint>, key: RemotePreSharedKey,
                             timeoutMillis: Long = CONNECT_TIMEOUT_MILLIS): RemoteMessageConnection = coroutineScope {
        val targets = endpoints.distinct()
        if (targets.isEmpty()) throw RemoteError.ConnectionFailed(localized("no address is available", "没有可用的地址"))
        val results = Channel<Result<RemoteMessageConnection>>(Channel.UNLIMITED)
        // Undispatched, so every attempt reports a result even when cancelled straight away.
        val attempts = targets.map { endpoint ->
            launch(start = CoroutineStart.UNDISPATCHED) {
                results.trySend(runCatching { open(endpoint, key, timeoutMillis) })
            }
        }
        var winner: RemoteMessageConnection? = null
        var lastError: RemoteError = RemoteError.TimedOut()
        repeat(attempts.size) {
            results.receive()
                .onSuccess { connection ->
                    if (winner == null) {
                        winner = connection
                        attempts.forEach { it.cancel() }
                    } else {
                        connection.close()
                    }
                }
                .onFailure { error ->
                    if (error is CancellationException || error is RemoteError.Closed) return@onFailure
                    val remote = RemoteError.from(error)
                    if (remote.isHandshakeFailure) {
                        // The Mac answered and refused the key; its other addresses would too.
                        lastError = remote
                        attempts.forEach { it.cancel() }
                    } else if (!lastError.isHandshakeFailure) {
                        lastError = remote
                    }
                }
        }
        winner ?: throw lastError
    }

    private suspend fun open(endpoint: RemoteEndpoint, key: RemotePreSharedKey, timeoutMillis: Long): RemoteMessageConnection {
        val socket = Socket()
        return blocking(onCancel = { runCatching { socket.close() } }, discard = { it.close() }) {
            RemoteTransport.open(socket, endpoint, key, timeoutMillis)
        }
    }

    private val threadCount = AtomicInteger()
    private val executor: ExecutorService = Executors.newCachedThreadPool { runnable ->
        Thread(runnable, "phoneuse-remote-${threadCount.incrementAndGet()}").apply { isDaemon = true }
    }

    /**
     * Runs blocking socket work on its own thread. Cancelling calls `onCancel`, which must make the
     * work fail promptly, such as by closing its socket; a result that arrives anyway is `discard`ed.
     */
    internal suspend fun <T> blocking(onCancel: () -> Unit, discard: (T) -> Unit = {}, work: () -> T): T =
        suspendCancellableCoroutine { continuation ->
            continuation.invokeOnCancellation { onCancel() }
            executor.execute {
                val result = runCatching(work)
                result.onSuccess { value ->
                    // Discarded when cancelled first, so a connection that opened late is closed.
                    continuation.resume(value) { _, late, _ -> discard(late) }
                }.onFailure { error ->
                    if (continuation.isActive) continuation.resumeWithException(RemoteError.from(error))
                }
            }
        }
}
