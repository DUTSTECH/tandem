package app.tandem.core

import java.io.Closeable
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream

/** An ordered, reliable byte pipe. It provides no security of its own. */
interface ByteStream : Closeable {
    fun read(count: Int): ByteArray
    fun write(data: ByteArray)
    override fun close()
}

class IoByteStream(private val input: InputStream, private val output: OutputStream, private val closer: Closeable) : ByteStream {
    override fun read(count: Int): ByteArray {
        val out = ByteArray(count)
        var n = 0
        while (n < count) {
            val r = input.read(out, n, count - n)
            if (r <= 0) throw EOFException()
            n += r
        }
        return out
    }
    override fun write(data: ByteArray) { output.write(data); output.flush() }
    override fun close() { try { closer.close() } catch (_: IOException) {} }
}

open class TandemException(message: String) : IOException(message)
class AuthenticationException : TandemException("Could not verify the other device")
class MalformedException : TandemException("Unexpected data")
class RejectedException : TandemException("The other device refused the file")
class TooLargeException(message: String) : TandemException(message)
