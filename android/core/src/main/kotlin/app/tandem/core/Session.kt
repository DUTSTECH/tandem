package app.tandem.core

import java.io.EOFException
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.security.SecureRandom
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutionException
import kotlin.concurrent.thread

/** Where the app stores one incoming file. The final file appears only after [finish]. */
interface FileSink {
    fun write(data: ByteArray, offset: Int, length: Int)
    fun finish()
    fun abort()
}

interface SessionHandler {
    fun onHello(s: Session, name: String)
    fun onClip(s: Session, text: String, seq: Long)
    /** Returns a sink to accept the file, or null to refuse it. */
    fun onOffer(s: Session, id: Long, name: String, size: Long): FileSink?
    fun onReceiving(s: Session, id: Long, name: String, received: Long, size: Long)
    fun onReceived(s: Session, id: Long, name: String, ok: Boolean)
    fun onUnpaired(s: Session)
}

/** The message layer on one authenticated link. */
class Session(private val channel: SecureChannel, val isBluetooth: Boolean, private val handler: SessionHandler) {
    private class Incoming(val sink: FileSink, val name: String, val size: Long) { var received = 0L }

    private val incoming = HashMap<Long, Incoming>()   // only used by the reader thread
    private val replies = ConcurrentHashMap<Long, CompletableFuture<Byte>>()
    private val cancelled: MutableSet<Long> = ConcurrentHashMap.newKeySet()
    private val clipLock = Any()
    private var clipSeq = 0L
    private var clip: java.io.ByteArrayOutputStream? = null
    @Volatile private var lastReceived = System.nanoTime()
    @Volatile var isClosed = false; private set

    /** Blocks until the link ends. */
    fun run(name: String) {
        val keepAlive = thread(isDaemon = true, name = "tandem-keepalive") {
            try {
                while (!isClosed) {
                    Thread.sleep(20_000)
                    if (System.nanoTime() - lastReceived > 65_000_000_000) channel.close() else send(PING)
                }
            } catch (_: Exception) {}
        }
        try {
            var short = name
            while (short.toByteArray().size > 64) short = short.dropLast(1)
            send(HELLO, short.toByteArray())
            while (true) {
                val m = channel.receive()
                lastReceived = System.nanoTime()
                handle(m)
            }
        } catch (_: Exception) {
        } finally {
            isClosed = true
            keepAlive.interrupt()
            channel.close()
            incoming.toMap().keys.forEach(::drop)
            replies.values.forEach { it.completeExceptionally(EOFException("Connection lost")) }
        }
    }

    fun close() = channel.close()

    private fun send(type: Byte, body: ByteArray = ByteArray(0)) = channel.send(byteArrayOf(type) + body)

    // Receiving

    private fun handle(m: ByteArray) {
        val body = ByteBuffer.wrap(m, 1, m.size - 1)
        fun need(n: Int) { if (body.remaining() < n) throw MalformedException() }
        fun long(): Long { need(8); return body.long }
        fun end() { if (body.hasRemaining()) throw MalformedException() }
        fun rest() = ByteArray(body.remaining()).also { body.get(it) }

        when (m[0]) {
            HELLO -> { if (body.remaining() > 64) throw MalformedException(); handler.onHello(this, FileNames.clean(text(rest()))) }
            PING -> { end(); send(PONG) }
            PONG -> end()
            CLIP -> {
                val seq = long(); need(1); val flags = body.get().toInt()
                if (flags !in 0..1) throw MalformedException()
                val buf = clip?.takeIf { clipSeq == seq } ?: java.io.ByteArrayOutputStream().also { clip = it; clipSeq = seq }
                if (buf.size() + body.remaining() > MAX_CLIP) throw MalformedException()
                buf.write(rest())
                if (flags == 1) { clip = null; handler.onClip(this, text(buf.toByteArray()), seq) }
            }
            FILE_OFFER -> {
                val id = long(); val size = long()
                if (body.remaining() > 1024 || id in incoming) throw MalformedException()
                val name = FileNames.clean(text(rest()))
                val ok = size >= 0 && incoming.size < MAX_INCOMING && (!isBluetooth || size <= MAX_BLUETOOTH_FILE)
                val sink = if (ok) try { handler.onOffer(this, id, name, size) } catch (_: Exception) { null } else null
                if (sink == null) send(FILE_CANCEL, id.bytes() + 1) else {
                    incoming[id] = Incoming(sink, name, size)
                    send(FILE_ACCEPT, id.bytes())
                }
            }
            FILE_DATA -> {
                val id = long(); val offset = long(); val n = body.remaining()
                val f = incoming[id] ?: return   // cancelled a moment ago
                if (offset != f.received || n > f.size - f.received) throw MalformedException()
                try { f.sink.write(m, body.arrayOffset() + body.position(), n) } catch (_: Exception) {
                    drop(id); send(FILE_CANCEL, id.bytes() + 2); return
                }
                f.received += n
                handler.onReceiving(this, id, f.name, f.received, f.size)
            }
            FILE_END -> {
                val id = long(); end()
                val f = incoming[id] ?: return
                if (f.received != f.size) throw MalformedException()
                try { f.sink.finish() } catch (_: Exception) { drop(id); send(FILE_CANCEL, id.bytes() + 2); return }
                incoming.remove(id)
                handler.onReceived(this, id, f.name, true)
                send(FILE_DONE, id.bytes())
            }
            FILE_ACCEPT, FILE_DONE -> { val id = long(); end(); replies.remove(id)?.complete(m[0]) }
            FILE_CANCEL -> {
                val id = long(); need(1); body.get(); end()
                drop(id)
                if (id in sending) cancelled.add(id)
                replies.remove(id)?.completeExceptionally(RejectedException())
            }
            UNPAIR -> { end(); handler.onUnpaired(this) }
            else -> throw MalformedException()
        }
    }

    private fun drop(id: Long) {
        val f = incoming.remove(id) ?: return
        try { f.sink.abort() } catch (_: Exception) {}
        handler.onReceived(this, id, f.name, false)
    }

    // Sending

    private val sending: MutableSet<Long> = ConcurrentHashMap.newKeySet()

    fun sendUnpair() = send(UNPAIR)

    fun sendClip(text: String, seq: Long) {
        val data = text.toByteArray()
        if (data.size > MAX_CLIP) throw TooLargeException("Copied text is over 1 MB")
        synchronized(clipLock) {
            var start = 0
            do {
                val end = minOf(start + CHUNK, data.size)
                send(CLIP, seq.bytes() + (if (end == data.size) 1 else 0) + data.copyOfRange(start, end))
                start = end
            } while (start < data.size)
        }
    }

    private fun reply(id: Long, type: Byte, body: ByteArray): Byte {
        val f = CompletableFuture<Byte>()
        replies[id] = f
        if (isClosed) throw EOFException("Connection lost")
        send(type, body)
        try { return f.get() } catch (e: ExecutionException) { throw e.cause ?: e }
    }

    /** Blocks until the other device has saved the file. */
    fun sendFile(name: String, size: Long, input: InputStream, progress: (Long) -> Unit) {
        if (isBluetooth && size > MAX_BLUETOOTH_FILE) throw TooLargeException("Files over 2 MB need Wi-Fi")
        val random = SecureRandom()
        val id = random.nextLong()
        var short = name
        while (short.toByteArray().size > 1024) short = short.drop(1)
        sending.add(id)
        try {
            if (reply(id, FILE_OFFER, id.bytes() + size.bytes() + short.toByteArray()) != FILE_ACCEPT) throw MalformedException()
            var offset = 0L
            val buf = ByteArray(CHUNK)
            while (offset < size) {
                if (id in cancelled) throw RejectedException()
                val n = input.read(buf, 0, minOf(buf.size.toLong(), size - offset).toInt())
                if (n <= 0) throw EOFException("The file changed while it was being sent")
                send(FILE_DATA, id.bytes() + offset.bytes() + buf.copyOf(n))
                offset += n
                progress(offset)
            }
            if (reply(id, FILE_END, id.bytes()) != FILE_DONE) throw MalformedException()
        } catch (e: Exception) {
            if (id !in cancelled && !isClosed) try { send(FILE_CANCEL, id.bytes() + 0) } catch (_: Exception) {}
            throw e
        } finally {
            sending.remove(id); cancelled.remove(id); replies.remove(id)
        }
    }

    companion object {
        const val HELLO: Byte = 1; const val PING: Byte = 2; const val PONG: Byte = 3; const val CLIP: Byte = 4
        const val FILE_OFFER: Byte = 5; const val FILE_ACCEPT: Byte = 6; const val FILE_DATA: Byte = 7
        const val FILE_END: Byte = 8; const val FILE_DONE: Byte = 9; const val FILE_CANCEL: Byte = 10
        const val PAIR_OK: Byte = 11; const val UNPAIR: Byte = 12
        const val MAX_CLIP = 1 shl 20
        const val MAX_BLUETOOTH_FILE = 2L shl 20
        private const val CHUNK = 60 * 1024
        private const val MAX_INCOMING = 8

        /** While pairing, the Mac's first message must be PAIR_OK, sent once the user has confirmed there. */
        fun awaitPairOk(channel: SecureChannel) {
            if (!channel.receive().contentEquals(byteArrayOf(PAIR_OK))) { channel.close(); throw MalformedException() }
        }

        private fun text(b: ByteArray): String = try {
            Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(b)).toString()
        } catch (_: CharacterCodingException) { throw MalformedException() }
    }
}

/** Drops the second copy of copied text that arrives over both links, and anything older than what is shown. */
class ClipGate {
    private var lastIn = 0L
    private var lastOut = 0L
    @Synchronized fun isNew(seq: Long) = (seq > lastIn).also { if (it) lastIn = seq }
    @Synchronized fun next(now: Long = System.currentTimeMillis()): Long { lastOut = maxOf(lastOut + 1, now); return lastOut }
}
