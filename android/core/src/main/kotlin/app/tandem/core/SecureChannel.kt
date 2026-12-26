package app.tandem.core

import java.security.GeneralSecurityException
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** Encrypted, authenticated and ordered records over a [ByteStream]. Any failure closes it for good. */
class SecureChannel internal constructor(private val stream: ByteStream, sendKey: ByteArray, receiveKey: ByteArray) {
    private val sendKey = SecretKeySpec(sendKey, "AES")
    private val receiveKey = SecretKeySpec(receiveKey, "AES")
    private val sendLock = Any()
    private var sendCounter = 0L      // guarded by sendLock
    private var receiveCounter = 0L   // only used by the single reader

    private fun cipher(mode: Int, key: SecretKeySpec, counter: Long, aad: ByteArray) =
        Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(mode, key, GCMParameterSpec(128, ByteArray(4) + counter.bytes()))
            updateAAD(aad)
        }

    fun send(plaintext: ByteArray) {
        require(plaintext.size in 1..MAX_PLAINTEXT)
        synchronized(sendLock) {
            try {
                val length = (plaintext.size + 16).bytes()
                val sealed = cipher(Cipher.ENCRYPT_MODE, sendKey, sendCounter, length).doFinal(plaintext)
                sendCounter++
                stream.write(length + sealed)
            } catch (e: Exception) { stream.close(); throw e }
        }
    }

    /** Call from one thread at a time. */
    fun receive(): ByteArray {
        try {
            val header = stream.read(4)
            val length = header.fold(0L) { a, b -> a shl 8 or (b.toLong() and 0xff) }
            if (length <= 16 || length > MAX_PLAINTEXT + 16) throw MalformedException()
            val sealed = stream.read(length.toInt())
            val plaintext = try {
                cipher(Cipher.DECRYPT_MODE, receiveKey, receiveCounter, header).doFinal(sealed)
            } catch (_: GeneralSecurityException) { throw AuthenticationException() }
            receiveCounter++
            return plaintext
        } catch (e: Exception) { stream.close(); throw e }
    }

    fun close() = stream.close()

    companion object { const val MAX_PLAINTEXT = 65536 }
}
