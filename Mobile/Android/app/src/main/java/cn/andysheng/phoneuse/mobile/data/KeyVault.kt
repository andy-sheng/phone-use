package cn.andysheng.phoneuse.mobile.data

import android.annotation.SuppressLint
import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.core.content.edit
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.remote.RemoteError
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * The keys this device holds for its paired Macs, like `RemoteKeychain` on the iPhone: each sealed
 * with an AES key that never leaves the Android Keystore, so a copied preferences file is useless.
 */
class KeyVault(context: Context) {
    private val preferences = context.getSharedPreferences("remote-keys", Context.MODE_PRIVATE)

    private val wrappingKey: SecretKey by lazy {
        val store = KeyStore.getInstance(KEYSTORE).apply { load(null) }
        (store.getKey(ALIAS, null) as? SecretKey) ?: KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE).run {
            init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                     .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                     .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                     .setKeySize(256)
                     .build())
            generateKey()
        }
    }

    fun key(account: String): ByteArray? {
        val sealed = preferences.getString(account, null) ?: return null
        return try {
            val bytes = Base64.decode(sealed, Base64.NO_WRAP)
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, wrappingKey, GCMParameterSpec(128, bytes, 0, IV_LENGTH))
            cipher.doFinal(bytes, IV_LENGTH, bytes.size - IV_LENGTH)
        } catch (e: Exception) {
            throw RemoteError.Rejected(string(R.string.pairing_key_read_failed, e.message ?: e.javaClass.simpleName))
        }
    }

    // KTX `edit` drops `commit`'s result, which says whether the key reached storage.
    @SuppressLint("UseKtx", "ApplySharedPref")
    fun setKey(key: ByteArray, account: String) {
        try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.ENCRYPT_MODE, wrappingKey)
            val sealed = cipher.iv + cipher.doFinal(key)
            check(cipher.iv.size == IV_LENGTH)
            if (!preferences.edit().putString(account, Base64.encodeToString(sealed, Base64.NO_WRAP)).commit()) {
                throw IllegalStateException(string(R.string.writing_failed))
            }
        } catch (e: Exception) {
            throw RemoteError.Rejected(string(R.string.pairing_key_save_failed, e.message ?: e.javaClass.simpleName))
        }
    }

    fun removeKey(account: String) {
        preferences.edit { remove(account) }
    }

    private companion object {
        const val KEYSTORE = "AndroidKeyStore"
        const val ALIAS = "cn.andysheng.phoneuse.remote"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val IV_LENGTH = 12
    }
}
