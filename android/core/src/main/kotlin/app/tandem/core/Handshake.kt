package app.tandem.core

import org.bouncycastle.crypto.agreement.X25519Agreement
import org.bouncycastle.crypto.generators.MLKEMKeyPairGenerator
import org.bouncycastle.crypto.kems.MLKEMExtractor
import org.bouncycastle.crypto.params.MLKEMKeyGenerationParameters
import org.bouncycastle.crypto.params.MLKEMParameters
import org.bouncycastle.crypto.params.MLKEMPrivateKeyParameters
import org.bouncycastle.crypto.params.MLKEMPublicKeyParameters
import org.bouncycastle.crypto.params.X25519PrivateKeyParameters
import org.bouncycastle.crypto.params.X25519PublicKeyParameters
import java.security.SecureRandom

class HandshakeResult(
    val channel: SecureChannel,
    /** Six digits that both devices show while pairing. */
    val checkCode: String,
    /** The new link key. Only meaningful, and only saved, after a confirmed pairing. */
    val newLinkKey: ByteArray,
)

/** The phone's half of the handshake in DESIGN.md. */
object Handshake {
    const val LINK: Byte = 0
    const val PAIR: Byte = 1
    const val MSG1_SIZE = 1697
    const val MSG2_SIZE = 1664
    private const val CIPHERTEXT_SIZE = 1568
    private val label = "tandem1".toByteArray()

    /** Blocking. The caller enforces a time limit by closing [stream]. */
    fun initiate(stream: ByteStream, mode: Byte, psk: ByteArray): HandshakeResult {
        require(psk.size == 32)
        val random = SecureRandom()
        val reveal = ByteArray(32).also(random::nextBytes)
        val nonce = ByteArray(32).also(random::nextBytes)
        val x = X25519PrivateKeyParameters(random)
        val kem = MLKEMKeyPairGenerator().run {
            init(MLKEMKeyGenerationParameters(random, MLKEMParameters.ml_kem_1024)); generateKeyPair()
        }

        val body1 = byteArrayOf(mode) + nonce + Crypto.sha256(reveal) + x.generatePublicKey().encoded +
            (kem.public as MLKEMPublicKeyParameters).encoded
        val k1 = Crypto.hkdf(psk, "tandem1 hello".toByteArray() + mode)
        val msg1 = body1 + Crypto.hmac(k1, body1)
        check(msg1.size == MSG1_SIZE)
        stream.write(msg1)

        val msg2 = stream.read(MSG2_SIZE)
        val body2 = msg2.copyOf(MSG2_SIZE - 32)
        val peerX = body2.copyOfRange(32, 64)
        val ciphertext = body2.copyOfRange(64, 64 + CIPHERTEXT_SIZE)

        val kemShared = MLKEMExtractor(kem.private as MLKEMPrivateKeyParameters).extractSecret(ciphertext)
        val xShared = ByteArray(32)
        try {
            X25519Agreement().run { init(x); calculateAgreement(X25519PublicKeyParameters(peerX, 0), xShared, 0) }
        } catch (_: RuntimeException) { throw AuthenticationException() }   // all-zero result

        val th = Crypto.sha256(label, msg1, body2)
        val prk = Crypto.extract(psk, kemShared + xShared)
        fun key(name: String, extra: ByteArray = ByteArray(0)) =
            Crypto.expand(prk, "tandem1 ".toByteArray() + name.toByteArray() + extra + th)

        if (!Crypto.same(Crypto.hmac(key("confirm r"), th), msg2.copyOfRange(MSG2_SIZE - 32, MSG2_SIZE)))
            throw AuthenticationException()
        stream.write(reveal + Crypto.hmac(key("confirm i"), th, reveal))

        val channel = SecureChannel(stream, sendKey = key("i2r"), receiveKey = key("r2i"))
        return HandshakeResult(channel, checkCode(key("sas", reveal)), key("link", reveal))
    }

    private fun checkCode(key: ByteArray): String {
        val n = (0 until 8).fold(0L) { a, i -> a shl 8 or (key[i].toLong() and 0xff) }
        return java.lang.Long.remainderUnsigned(n, 1_000_000).toString().padStart(6, '0')
    }
}
