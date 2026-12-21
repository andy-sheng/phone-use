package cn.andysheng.phoneuse.remote

import org.bouncycastle.tls.AlertDescription
import org.bouncycastle.tls.TlsFatalAlert
import org.bouncycastle.tls.TlsFatalAlertReceived
import java.io.EOFException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.PortUnreachableException
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.UnknownHostException

/** The failures the iPhone app reports, with the same wording. */
sealed class RemoteError(message: String) : Exception(message) {
    class Closed : RemoteError("连接已断开")
    class TimedOut : RemoteError("连接超时")

    /** `handshake` marks a failed TLS handshake: with pre-shared keys, the peers hold different keys. */
    class ConnectionFailed(val detail: String, val handshake: Boolean = false) : RemoteError("无法连接：$detail")
    class ProtocolViolation(val detail: String) : RemoteError("通信数据无效：$detail")
    class Rejected(val text: String) : RemoteError(text)

    /** The TLS handshake failed: a wrong pairing code, or a key the Mac no longer accepts. */
    val isHandshakeFailure: Boolean get() = this is ConnectionFailed && handshake

    /** The path failed before the Mac could answer; another path may still reach it. */
    val allowsFallback: Boolean
        get() = when (this) {
            is Closed, is TimedOut -> true
            is ConnectionFailed -> !handshake
            is ProtocolViolation, is Rejected -> false
        }

    override fun equals(other: Any?): Boolean =
        other is RemoteError && other::class == this::class && other.message == message

    override fun hashCode(): Int = 31 * this::class.hashCode() + (message?.hashCode() ?: 0)

    override fun toString(): String = message ?: ""

    companion object {
        const val UNREACHABLE = "Mac 不在线，或 PhoneUse 的远程访问已关闭"

        /** What a socket or TLS failure means to the user. */
        fun from(error: Throwable): RemoteError = when (error) {
            is RemoteError -> error
            is TlsFatalAlertReceived ->
                ConnectionFailed("TLS ${AlertDescription.getText(error.alertDescription)}（配对信息可能已失效）", handshake = true)
            is TlsFatalAlert ->
                ConnectionFailed("TLS ${AlertDescription.getText(error.alertDescription)}（配对信息可能已失效）", handshake = true)
            // The peer hung up, before or during the handshake, without trying a key.
            is EOFException -> Closed()
            is SocketTimeoutException -> TimedOut()
            is ConnectException, is NoRouteToHostException, is PortUnreachableException -> ConnectionFailed(UNREACHABLE)
            is UnknownHostException -> ConnectionFailed("找不到地址 ${error.message ?: ""}".trim())
            is SocketException -> if (error.message?.contains("closed", ignoreCase = true) == true) Closed()
                                  else ConnectionFailed(UNREACHABLE)
            else -> ConnectionFailed(error.message ?: error.javaClass.simpleName)
        }
    }
}
