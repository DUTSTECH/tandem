package app.tandem.core

import java.security.MessageDigest
import java.util.Base64
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

internal object Crypto {
    fun sha256(vararg parts: ByteArray): ByteArray =
        MessageDigest.getInstance("SHA-256").run { parts.forEach(::update); digest() }

    fun hmac(key: ByteArray, vararg parts: ByteArray): ByteArray =
        Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(key, "HmacSHA256")); parts.forEach(::update); doFinal() }

    /** HKDF (RFC 5869). An empty salt means 32 zero bytes. */
    fun extract(salt: ByteArray, ikm: ByteArray) = hmac(if (salt.isEmpty()) ByteArray(32) else salt, ikm)

    /** One block of output is all that is ever needed here. */
    fun expand(prk: ByteArray, info: ByteArray, length: Int = 32): ByteArray {
        require(length <= 32)
        return hmac(prk, info, byteArrayOf(1)).copyOf(length)
    }

    fun hkdf(ikm: ByteArray, info: ByteArray, length: Int = 32) = expand(extract(ByteArray(0), ikm), info, length)

    fun same(a: ByteArray, b: ByteArray) = MessageDigest.isEqual(a, b)
}

internal fun Long.bytes() = ByteArray(8) { (this ushr (56 - 8 * it)).toByte() }
internal fun Int.bytes() = ByteArray(4) { (this ushr (24 - 8 * it)).toByte() }

/** Identifiers that only the two paired devices can link to each other. They change at midnight UTC. */
object BluetoothIds {
    fun day(millis: Long = System.currentTimeMillis()) = (millis / 86_400_000).toInt()
    fun service(psk: ByteArray, day: Int) = derive("tandem1 ble", psk, day)
    fun port(psk: ByteArray, day: Int) = derive("tandem1 psm", psk, day)

    private fun derive(label: String, psk: ByteArray, day: Int): UUID {
        val b = Crypto.hkdf(psk, label.toByteArray() + day.bytes(), 16)
        b[6] = (b[6].toInt() and 0x0f or 0x40).toByte()
        b[8] = (b[8].toInt() and 0x3f or 0x80).toByte()
        fun long(at: Int) = (0 until 8).fold(0L) { a, i -> a shl 8 or (b[at + i].toLong() and 0xff) }
        return UUID(long(0), long(8))
    }
}

/** What the Mac's QR code says: `tandem://pair?v=1&s=<secret>&h=<address:port,...>`. */
class PairingCode private constructor(val secret: ByteArray, val hosts: List<Pair<String, Int>>) {
    companion object {
        private val pattern = Regex("""tandem://pair\?v=1&s=([A-Za-z0-9_-]{43})&h=([0-9.:,]{0,200})""")

        /** Returns null for anything that is not exactly a pairing code. */
        fun parse(text: String): PairingCode? {
            val m = pattern.matchEntire(text.trim()) ?: return null
            val secret = try { Base64.getUrlDecoder().decode(m.groupValues[1]) } catch (_: IllegalArgumentException) { return null }
            if (secret.size != 32) return null
            val hosts = m.groupValues[2].split(",").mapNotNull { h ->
                val p = h.split(":")
                val port = p.getOrNull(1)?.toIntOrNull()
                val octets = p[0].split(".").map { it.toIntOrNull() ?: -1 }
                if (p.size == 2 && port in 1..65535 && octets.size == 4 && octets.all { it in 0..255 }) p[0] to port!! else null
            }
            return PairingCode(secret, hosts.take(6))
        }
    }
}
