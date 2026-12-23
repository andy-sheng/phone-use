package cn.andysheng.phoneuse.remote

import org.bouncycastle.crypto.agreement.X25519Agreement
import org.bouncycastle.crypto.params.X25519PrivateKeyParameters
import org.bouncycastle.crypto.params.X25519PublicKeyParameters
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Pairing with a four-digit code the Mac shows while its pairing window is open.
 *
 * The code only gates a short, single-use window: the TLS key derived from it is weak, so the
 * long-term client key comes from an X25519 exchange inside that TLS session.
 */
object RemotePairing {
    /** TLS identity a client presents while pairing with a Mac it found over Bonjour. */
    const val IDENTITY = "pair"
    /** TLS identity a client presents while pairing with a Mac reached by an entered address. */
    const val DIRECT_IDENTITY = "pair-direct"
    const val CODE_LENGTH = 4
    /** Bonjour TXT key set to `1` while the Mac accepts a pairing. */
    const val TXT_KEY = "pair"

    fun isValidCode(code: String): Boolean = code.length == CODE_LENGTH && code.all { it in '0'..'9' }

    /**
     * The TLS key both sides derive from the code: bound to one Mac when the client found it over
     * Bonjour, or null for a Mac reached by an entered address.
     */
    fun key(code: String, hostID: String?): ByteArray = RemoteCrypto.hkdf(
        ikm = code.toByteArray(Charsets.UTF_8),
        salt = (hostID ?: "").toByteArray(Charsets.UTF_8),
        info = (if (hostID == null) "phoneuse-pairing-direct-v1" else "phoneuse-pairing-v1").toByteArray(Charsets.UTF_8),
        length = RemoteTransport.KEY_LENGTH,
    )

    /** An ephemeral X25519 key pair for one pairing. */
    class Exchange(random: SecureRandom = SecureRandom()) {
        private val privateKey = X25519PrivateKeyParameters(random)
        val publicKey: ByteArray = privateKey.generatePublicKey().encoded

        internal constructor(privateKey: ByteArray) : this(FixedRandom(privateKey))

        /** The long-term client key from the pairing session's key exchange. */
        fun clientKey(peerPublicKey: ByteArray, nonce: ByteArray, clientID: String): ByteArray {
            if (peerPublicKey.size != X25519PublicKeyParameters.KEY_SIZE) throw RemoteError.ProtocolViolation(localized("invalid pairing public key", "配对公钥无效"))
            val secret = ByteArray(X25519Agreement().agreementSize)
            try {
                X25519Agreement().apply { init(privateKey) }.calculateAgreement(X25519PublicKeyParameters(peerPublicKey, 0), secret, 0)
            } catch (e: IllegalStateException) {
                throw RemoteError.ProtocolViolation(localized("invalid pairing public key", "配对公钥无效"))
            }
            return RemoteCrypto.hkdf(secret, nonce, "phoneuse-client-key-v1:$clientID".toByteArray(Charsets.UTF_8),
                                     RemoteTransport.KEY_LENGTH)
        }
    }

    /** Feeds a fixed private key to the key generator, for test vectors. */
    private class FixedRandom(private val bytes: ByteArray) : SecureRandom() {
        override fun nextBytes(out: ByteArray) {
            require(out.size == bytes.size) { "X25519 private keys are ${bytes.size} bytes" }
            bytes.copyInto(out)
        }
    }

    internal fun isIdentifier(value: String): Boolean =
        value.length in 1..64 && value.all { it.isAsciiLetterOrDigit() || it == '-' }

    /** IPv4, IPv6 (optionally with a zone) or a DNS name. */
    internal fun isAddress(value: String): Boolean =
        value.length in 1..255 && value.all { it.isAsciiLetterOrDigit() || it in ".:-%_" }

    private fun Char.isAsciiLetterOrDigit(): Boolean = this in 'a'..'z' || this in 'A'..'Z' || this in '0'..'9'
}

/** Proof of the paired key: HMAC-SHA256(key, nonce ‖ clientID). */
object RemoteProof {
    fun make(key: ByteArray, nonce: ByteArray, clientID: String): ByteArray =
        RemoteCrypto.hmac(key, nonce + clientID.toByteArray(Charsets.UTF_8))

    fun verify(proof: ByteArray, key: ByteArray, nonce: ByteArray, clientID: String): Boolean =
        MessageDigest.isEqual(proof, make(key, nonce, clientID))
}

internal object RemoteCrypto {
    private const val HMAC = "HmacSHA256"
    private const val HASH_LENGTH = 32

    fun hmac(key: ByteArray, data: ByteArray): ByteArray = Mac.getInstance(HMAC).run {
        // An empty HMAC key pads to the same block of zeros as one of HASH_LENGTH zero bytes, which
        // SecretKeySpec accepts where it refuses an empty key.
        init(SecretKeySpec(if (key.isEmpty()) ByteArray(HASH_LENGTH) else key, HMAC))
        doFinal(data)
    }

    /** RFC 5869 HKDF with SHA-256, as CryptoKit's `HKDF<SHA256>`. */
    fun hkdf(ikm: ByteArray, salt: ByteArray, info: ByteArray, length: Int): ByteArray {
        val prk = hmac(salt, ikm)
        val mac = Mac.getInstance(HMAC).apply { init(SecretKeySpec(prk, HMAC)) }
        val output = ByteArrayOutputStream(length + HASH_LENGTH)
        var block = ByteArray(0)
        var counter = 1
        while (output.size() < length) {
            mac.update(block)
            mac.update(info)
            mac.update(counter.toByte())
            block = mac.doFinal()
            output.write(block)
            counter++
        }
        return output.toByteArray().copyOf(length)
    }
}
