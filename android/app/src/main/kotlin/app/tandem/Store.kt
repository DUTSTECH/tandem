package app.tandem

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Saves the link key encrypted by a key that never leaves the phone's secure hardware. */
class Store(context: Context) {
    private val file = File(context.noBackupFilesDir, "link")
    private val prefs = context.getSharedPreferences("tandem", Context.MODE_PRIVATE)

    var macName: String
        get() = prefs.getString("mac", null) ?: "Mac"
        set(v) = prefs.edit().putString("mac", v).apply()

    /** Addresses that worked before, tried first to reconnect quickly. */
    var hosts: List<Pair<String, Int>>
        get() = prefs.getString("hosts", "")!!.split(",").mapNotNull { h ->
            val i = h.lastIndexOf('|'); if (i > 0) h.take(i) to h.substring(i + 1).toInt() else null
        }
        set(v) = prefs.edit().putString("hosts", v.take(6).joinToString(",") { "${it.first}|${it.second}" }).apply()

    val isPaired get() = file.exists()

    fun load(): ByteArray? = try {
        val b = file.readBytes()
        val key = keyStore().getKey(ALIAS, null) as SecretKey
        Cipher.getInstance(MODE).run { init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, b, 0, 12)); doFinal(b, 12, b.size - 12) }
            .takeIf { it.size == 32 }
    } catch (_: Exception) { null }

    fun save(linkKey: ByteArray) {
        val key = try { generate(strongBox = true) } catch (_: StrongBoxUnavailableException) { generate(strongBox = false) }
        val cipher = Cipher.getInstance(MODE).apply { init(Cipher.ENCRYPT_MODE, key) }
        val temp = File(file.path + ".new")
        temp.writeBytes(cipher.iv + cipher.doFinal(linkKey))
        check(temp.renameTo(file))
    }

    fun forget() {
        file.delete()
        try { keyStore().deleteEntry(ALIAS) } catch (_: Exception) {}
        prefs.edit().clear().apply()
    }

    private fun keyStore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private fun generate(strongBox: Boolean): SecretKey = KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
        init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setIsStrongBoxBacked(strongBox).build())
        generateKey()
    }

    private companion object { const val ALIAS = "link"; const val MODE = "AES/GCM/NoPadding" }
}
