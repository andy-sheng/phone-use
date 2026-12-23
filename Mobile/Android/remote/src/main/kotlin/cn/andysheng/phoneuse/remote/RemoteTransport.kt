package cn.andysheng.phoneuse.remote

import org.bouncycastle.tls.BasicTlsPSKIdentity
import org.bouncycastle.tls.CipherSuite
import org.bouncycastle.tls.PSKTlsClient
import org.bouncycastle.tls.ProtocolVersion
import org.bouncycastle.tls.TlsClientProtocol
import org.bouncycastle.tls.crypto.TlsCrypto
import org.bouncycastle.tls.crypto.impl.jcajce.JcaTlsCryptoProvider
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.EOFException
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.security.SecureRandom
import java.util.concurrent.atomic.AtomicBoolean

/** A TLS pre-shared key and the identity a client presents for it. */
class RemotePreSharedKey(val identity: String, val key: ByteArray)

/** A Mac's address and port to connect to: entered, saved, or resolved from Bonjour. */
data class RemoteEndpoint(val host: String, val port: Int) {
    override fun toString(): String = RemoteAddress.format(host, port)
}

/**
 * TCP + TLS 1.2 with pre-shared keys, as the Mac's listener speaks it: a paired client and the
 * Mac hold the same random 256-bit key, so neither side needs a certificate.
 */
object RemoteTransport {
    /** Bonjour service type the Mac advertises. */
    const val SERVICE_TYPE = "_phoneuse._tcp"
    /** TXT record key holding the Mac's stable host identifier. */
    const val HOST_TXT_KEY = "host"
    /** TXT record key holding the Mac's model, for its icon. Absent from older Macs. */
    const val MODEL_TXT_KEY = "model"
    const val KEY_LENGTH = 32

    private val random = SecureRandom()
    private val crypto: TlsCrypto by lazy { JcaTlsCryptoProvider().create(random) }

    fun randomKey(): ByteArray = ByteArray(KEY_LENGTH).also(random::nextBytes)

    /**
     * A Bonjour service name with its DNS-SD escapes undone, such as `Andy\032的\032Mac`, which
     * some Android versions report instead of the Mac's own name.
     */
    fun unescapeServiceName(name: String): String {
        if ('\\' !in name) return name
        val bytes = java.io.ByteArrayOutputStream()
        var index = 0
        while (index < name.length) {
            if (name[index] == '\\') {
                val digits = name.substring(index + 1, minOf(index + 4, name.length))
                if (digits.length == 3 && digits.all { it in '0'..'9' } && digits.toInt() < 256) {
                    bytes.write(digits.toInt())
                    index += 4
                    continue
                }
                if (index + 1 < name.length) index++
            }
            val codePoint = name.codePointAt(index)
            bytes.write(String(Character.toChars(codePoint)).toByteArray(Charsets.UTF_8))
            index += Character.charCount(codePoint)
        }
        return bytes.toString(Charsets.UTF_8.name())
    }

    private class Client(crypto: TlsCrypto, psk: RemotePreSharedKey) :
        PSKTlsClient(crypto, BasicTlsPSKIdentity(psk.identity, psk.key)) {
        override fun getSupportedCipherSuites(): IntArray = intArrayOf(CipherSuite.TLS_PSK_WITH_AES_128_GCM_SHA256)
        override fun getSupportedVersions(): Array<ProtocolVersion> = ProtocolVersion.TLSv12.only()
    }

    /**
     * Connects `socket` to `endpoint` and completes the TLS handshake within `timeoutMillis`.
     * Blocks; closing the socket from another thread aborts it.
     */
    fun open(socket: Socket, endpoint: RemoteEndpoint, psk: RemotePreSharedKey, timeoutMillis: Long): RemoteMessageConnection {
        val started = System.nanoTime()
        fun remaining(): Int {
            val left = timeoutMillis - (System.nanoTime() - started) / 1_000_000
            if (left <= 0) throw RemoteError.TimedOut()
            return left.coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
        }
        try {
            socket.tcpNoDelay = true
            socket.keepAlive = true
            socket.connect(InetSocketAddress(endpoint.host, endpoint.port), remaining())
            socket.soTimeout = remaining()
            val protocol = TlsClientProtocol(socket.getInputStream(), socket.getOutputStream())
            protocol.connect(Client(crypto, psk))
            socket.soTimeout = 0
            return RemoteMessageConnection(socket, protocol)
        } catch (e: Throwable) {
            runCatching { socket.close() }
            throw RemoteError.from(e)
        }
    }
}

/**
 * Framed messages over a TLS connection: one byte of kind, a big-endian 32-bit length, then the
 * payload. JSON carries control messages; binary carries video, sound and screenshots.
 */
class RemoteMessageConnection internal constructor(private val socket: Socket, private val tls: TlsClientProtocol) {
    sealed class Message {
        class Json(val data: ByteArray) : Message()
        class Binary(val data: ByteArray) : Message()
    }

    private val input = DataInputStream(BufferedInputStream(tls.inputStream, 256 * 1024))
    private val writeLock = Any()
    private val closed = AtomicBoolean(false)
    private var readTimeout = 0

    val isClosed: Boolean get() = closed.get()

    /** Writes one message. Safe from any thread; blocks while the network takes it. */
    fun send(message: Message) {
        val (kind, payload) = when (message) {
            is Message.Json -> 0 to message.data
            is Message.Binary -> 1 to message.data
        }
        if (payload.size > MAXIMUM_PAYLOAD) throw RemoteError.ProtocolViolation(localized("message too large", "消息过大"))
        val frame = ByteArray(5 + payload.size)
        frame[0] = kind.toByte()
        frame[1] = (payload.size ushr 24).toByte()
        frame[2] = (payload.size ushr 16).toByte()
        frame[3] = (payload.size ushr 8).toByte()
        frame[4] = payload.size.toByte()
        payload.copyInto(frame, 5)
        try {
            synchronized(writeLock) {
                tls.outputStream.write(frame)
                tls.outputStream.flush()
            }
        } catch (e: IOException) {
            throw if (closed.get()) RemoteError.Closed() else RemoteError.from(e)
        }
    }

    fun sendJson(message: ClientMessage) = send(Message.Json(message.encode()))

    /** The next message. Only one thread may receive. `timeoutMillis` of 0 waits indefinitely. */
    fun receive(timeoutMillis: Int = 0): Message {
        try {
            if (readTimeout != timeoutMillis) {
                socket.soTimeout = timeoutMillis
                readTimeout = timeoutMillis
            }
            val kind = input.read()
            if (kind < 0) throw EOFException()
            val length = input.readInt()
            if (length < 0 || length > MAXIMUM_PAYLOAD) throw RemoteError.ProtocolViolation(localized("message too large", "消息过大"))
            val payload = ByteArray(length)
            input.readFully(payload)
            return when (kind) {
                0 -> Message.Json(payload)
                1 -> Message.Binary(payload)
                else -> throw RemoteError.ProtocolViolation(localized("unknown message type", "未知消息类型"))
            }
        } catch (e: SocketTimeoutException) {
            close()
            throw RemoteError.TimedOut()
        } catch (e: RemoteError) {
            throw e
        } catch (e: Throwable) {
            throw if (closed.get()) RemoteError.Closed() else RemoteError.from(e)
        }
    }

    /** Closes the connection; a blocked `receive` or `send` then fails with `Closed`. */
    fun close() {
        if (closed.compareAndSet(false, true)) runCatching { socket.close() }
    }

    companion object {
        const val MAXIMUM_PAYLOAD = 64 shl 20
    }
}
