package app.tandem

import android.app.Application
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.StatFs
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import app.tandem.core.ClipGate
import app.tandem.core.FileSink
import app.tandem.core.Handshake
import app.tandem.core.RejectedException
import app.tandem.core.Session
import app.tandem.core.SessionHandler
import app.tandem.core.TooLargeException
import java.io.File
import java.io.FileNotFoundException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import kotlin.concurrent.thread

class App : Application() {
    override fun onCreate() { super.onCreate(); Link.init(this) }
}

class Transfer(val name: String, val outgoing: Boolean) {
    enum class State { WAITING, MOVING, DONE, FAILED }
    @Volatile var state = State.WAITING
    @Volatile var note = ""
    @Volatile var fraction = 0f
    @Volatile var uri: Uri? = null
    internal var size = -1L
    internal var id = 0L
    internal var temp: File? = null
}

/** A pause that can be cut short. */
private class Pause {
    private val lock = Object()
    private var nudged = false
    fun nudge() = synchronized(lock) { nudged = true; lock.notifyAll() }
    /** Returns true if it was cut short. */
    fun sleep(ms: Long): Boolean = synchronized(lock) { if (!nudged) lock.wait(ms); nudged.also { nudged = false } }
}

/** Everything about the connection to the Mac. Lives as long as the process; [LinkService] keeps that alive. */
object Link : SessionHandler {
    private lateinit var app: Application
    lateinit var store: Store; private set
    lateinit var connector: Connector; private set
    private val main = Handler(Looper.getMainLooper())
    private val out = Executors.newCachedThreadPool()
    val listeners = CopyOnWriteArrayList<() -> Unit>()
    val transfers = CopyOnWriteArrayList<Transfer>()
    @Volatile var wifi: Session? = null; private set
    @Volatile var bluetooth: Session? = null; private set
    private val gate = ClipGate()
    private class Pending(val text: String, val seq: Long, val at: Long)
    @Volatile private var pending: Pending? = null

    @Volatile private var generation = 0   // loops from an older generation stop
    private val wifiPause = Pause()
    private val bluetoothPause = Pause()
    private val filePause = Pause()
    private val queue = LinkedBlockingQueue<Transfer>()

    val isConnected get() = wifi != null || bluetooth != null
    val status get() = when {
        wifi != null && bluetooth != null -> "Connected by Wi-Fi and Bluetooth"
        wifi != null -> "Connected by Wi-Fi"
        bluetooth != null -> "Connected by Bluetooth"
        else -> "Not connected"
    }

    fun init(a: Application) {
        app = a; store = Store(a); connector = Connector(a)
        thread(isDaemon = true, name = "tandem-files") { while (true) sendNext(queue.take()) }
    }

    fun changed() { main.post { listeners.forEach { it() } } }
    fun say(text: String) { main.post { android.widget.Toast.makeText(app, text, android.widget.Toast.LENGTH_SHORT).show() } }

    // Connecting

    @Synchronized fun start() {
        if (generation % 2 == 1) { nudge(); return }
        val key = store.load() ?: return
        val g = ++generation
        thread(isDaemon = true, name = "tandem-wifi") {
            loop(g, wifiPause) {
                connector.wifi(Handshake.LINK, key, store.hosts)?.let { (r, host) ->
                    store.hosts = listOf(host) + (store.hosts - host)
                    Session(r.channel, false, this)
                }
            }
        }
        thread(isDaemon = true, name = "tandem-bluetooth") {
            loop(g, bluetoothPause) { connector.bluetooth(Handshake.LINK, key)?.let { Session(it.channel, true, this) } }
        }
    }

    @Synchronized fun stop() {
        if (generation % 2 == 1) generation++
        wifi?.close(); bluetooth?.close(); nudge()
    }

    /** Called when something changed that makes a new attempt worthwhile. */
    fun nudge() { wifiPause.nudge(); bluetoothPause.nudge() }
    fun wifiLost() { wifi?.close() }

    private fun loop(g: Int, pause: Pause, connect: () -> Session?) {
        val waits = longArrayOf(3_000, 5_000, 10_000, 20_000, 60_000, 180_000)
        val power = app.getSystemService(PowerManager::class.java)
        var n = 0
        while (generation == g) {
            val s = try { connect() } catch (_: Exception) { null }
            if (s != null) { n = 0; if (generation == g) run(s) else s.close() }
            if (generation != g) return
            changed()
            // The long waits save battery, so they are only for when the phone is not in use. Turning the screen on ends them.
            if (pause.sleep(if (power.isInteractive) minOf(waits[n], 20_000) else waits[n])) n = 0 else n = minOf(n + 1, waits.size - 1)
        }
    }

    private fun run(s: Session) {
        if (s.isBluetooth) bluetooth = s else wifi = s
        changed(); filePause.nudge()
        pending?.takeIf { System.currentTimeMillis() - it.at < 300_000 }?.let { p -> out.execute { try { s.sendClip(p.text, p.seq) } catch (_: Exception) {} } }
        s.run(android.provider.Settings.Global.getString(app.contentResolver, "device_name") ?: android.os.Build.MODEL)
        if (s.isBluetooth) bluetooth = null else wifi = null
        changed()
    }

    fun paired(key: ByteArray, host: Pair<String, Int>?) {
        stop(); store.forget(); store.save(key)
        store.hosts = listOfNotNull(host)
        LinkService.start(app); changed()
    }

    fun unpair() {
        val all = listOfNotNull(wifi, bluetooth)
        out.execute { all.forEach { try { it.sendUnpair() } catch (_: Exception) {} }; forget() }
    }

    private fun forget() { pending = null; store.forget(); stop(); app.stopService(android.content.Intent(app, LinkService::class.java)); changed() }

    // Clipboard

    /** Sends text to the Mac's clipboard and says what happened. */
    fun sendClip(text: String) {
        if (!store.isPaired) { say("Open Tandem and pair your Mac first"); return }
        if (text.isEmpty()) { say("There is no text to send"); return }
        val bytes = text.toByteArray().size
        if (bytes > Session.MAX_CLIP) { say("Text over 1 MB can't be sent"); return }
        val p = Pending(text, gate.next(), System.currentTimeMillis())
        pending = p
        // Short text goes over both links. The Mac keeps whichever copy arrives first.
        val to = if (bytes <= 64 * 1024) listOfNotNull(wifi, bluetooth) else listOfNotNull(wifi ?: bluetooth)
        to.forEach { s -> out.execute { try { s.sendClip(text, p.seq) } catch (_: Exception) {} } }
        if (to.isEmpty()) { LinkService.start(app); nudge(); say("Will copy to your Mac when it connects") } else say("Copied to ${store.macName}")
    }

    override fun onClip(s: Session, text: String, seq: Long) {
        if (!gate.isNew(seq)) return
        pending = null
        main.post {
            try {
                check(text.length <= 250_000)   // Android cannot hold much more than this on the clipboard
                app.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("From Mac", text))
            } catch (_: Exception) {
                out.execute {
                    val b = text.toByteArray()
                    try { MediaSink("Copied text.txt", b.size.toLong()).run { write(b, 0, b.size); finish() }; say("Long text saved in Downloads") } catch (_: Exception) {}
                }
            }
        }
    }

    // Files

    fun sendFiles(uris: List<Uri>) {
        if (!store.isPaired) { say("Open Tandem and pair your Mac first"); return }
        // Other apps choose these links. Refusing file: links stops them from naming Tandem's own private files.
        val ok = uris.filter { it.scheme == "content" && it.authority?.contains(app.packageName) != true }.take(200)
        if (ok.isEmpty()) { say("That can't be shared"); return }
        LinkService.start(app)
        ok.forEach { uri ->
            out.execute {
                val t = try { describe(uri) } catch (_: Exception) { Transfer("File", true).apply { state = Transfer.State.FAILED; note = "The file could not be read" } }
                add(t); if (t.state == Transfer.State.WAITING) queue.put(t)
            }
        }
        if (!isConnected) { nudge(); say("Will send when your Mac connects") } else say("Sending to ${store.macName}")
    }

    private fun describe(uri: Uri): Transfer {
        var name = "File"; var size = -1L
        app.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
            if (c.moveToFirst()) { c.getString(0)?.let { name = it }; if (!c.isNull(1)) size = c.getLong(1) }
        }
        if (!name.contains('.')) app.contentResolver.getType(uri)?.let(MimeTypeMap.getSingleton()::getExtensionFromMimeType)?.let { name += ".$it" }
        return Transfer(name, true).also { it.uri = uri; it.size = size }
    }

    private fun add(t: Transfer) {
        transfers.add(0, t)
        while (transfers.size > 30) transfers.remove(transfers.lastOrNull { it.state == Transfer.State.DONE || it.state == Transfer.State.FAILED } ?: break)
        changed()
    }

    private fun sendNext(t: Transfer) {
        fun fail(why: String) { t.state = Transfer.State.FAILED; t.note = why }
        var tries = 0
        try {
            // Some apps report no size or a wrong one, so a private copy settles it. Deleted below.
            app.contentResolver.openAssetFileDescriptor(t.uri!!, "r")!!.use { fd ->
                if (fd.length >= 0) t.size = fd.length else {
                    val f = File.createTempFile("send", null, app.cacheDir); t.temp = f
                    fd.createInputStream().use { i -> f.outputStream().use(i::copyTo) }
                    t.size = f.length()
                }
            }
            while (t.state != Transfer.State.DONE && t.state != Transfer.State.FAILED) {
                val s = wifi ?: bluetooth?.takeIf { t.size <= Session.MAX_BLUETOOTH_FILE }
                if (!store.isPaired) { fail("No Mac is paired"); break }
                if (s == null) { t.note = if (bluetooth != null) "Waiting for Wi-Fi" else "Waiting for your Mac"; changed(); filePause.sleep(30_000); continue }
                t.state = Transfer.State.MOVING; t.fraction = 0f; changed()
                try {
                    awake {
                        (t.temp?.inputStream() ?: app.contentResolver.openInputStream(t.uri!!)!!).use { input ->
                            s.sendFile(t.name, t.size, input) { done -> progress(t, done, t.size) }
                        }
                    }
                    t.state = Transfer.State.DONE; t.note = "Sent"
                } catch (e: FileNotFoundException) { throw e } catch (e: SecurityException) { throw e
                } catch (_: RejectedException) { fail("Your Mac could not save it")
                } catch (e: TooLargeException) { fail(e.message!!)
                } catch (_: Exception) {
                    if (++tries >= 4) fail("The connection was lost") else { t.state = Transfer.State.WAITING; filePause.sleep(1_000) }
                }
            }
        } catch (_: Exception) { fail("The file could not be read") }
        t.temp?.delete()
        changed()
    }

    private fun progress(t: Transfer, done: Long, size: Long) {
        val f = if (size == 0L) 1f else done.toFloat() / size
        if (f - t.fraction >= 0.01f || f == 1f) { t.fraction = f; changed() }
    }

    /** Keeps the phone and its Wi-Fi awake while a file moves. */
    private fun awake(work: () -> Unit) {
        val cpu = app.getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "tandem:file")
        val radio = app.getSystemService(WifiManager::class.java).createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "tandem:file")
        cpu.acquire(3_600_000); radio.acquire()
        try { work() } finally { if (cpu.isHeld) cpu.release(); radio.release() }
    }

    /** Writes into Downloads/Tandem. The file stays hidden from other apps until it is complete. */
    private class MediaSink(name: String, size: Long) : FileSink {
        private val resolver = app.contentResolver
        val uri: Uri
        private val stream: java.io.OutputStream
        init {
            check(StatFs(Environment.getExternalStorageDirectory().path).availableBytes - size > 500_000_000)
            val type = MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
            uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, type ?: "application/octet-stream")
                put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/Tandem")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            })!!
            stream = resolver.openOutputStream(uri)!!
        }
        override fun write(data: ByteArray, offset: Int, length: Int) = stream.write(data, offset, length)
        override fun finish() { stream.close(); check(resolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null) == 1) }
        override fun abort() { try { stream.close() } finally { resolver.delete(uri, null, null) } }
    }

    override fun onOffer(s: Session, id: Long, name: String, size: Long): FileSink {
        val sink = MediaSink(name, size)
        add(Transfer(name, false).also { it.id = id; it.uri = sink.uri; it.state = Transfer.State.MOVING; it.size = size })
        return sink
    }
    private fun incoming(id: Long) = transfers.firstOrNull { !it.outgoing && it.id == id && it.state == Transfer.State.MOVING }
    override fun onReceiving(s: Session, id: Long, name: String, received: Long, size: Long) { incoming(id)?.let { progress(it, received, size) } }
    override fun onReceived(s: Session, id: Long, name: String, ok: Boolean) {
        val t = incoming(id) ?: return
        t.fraction = 1f
        if (ok) { t.state = Transfer.State.DONE; t.note = "Saved in Downloads/Tandem"; LinkService.notifyReceived(app, t) }
        else { t.uri = null; t.state = Transfer.State.FAILED; t.note = "The transfer was interrupted" }
        changed()
    }

    override fun onHello(s: Session, name: String) { store.macName = name; changed() }
    override fun onUnpaired(s: Session) { out.execute { forget() }; say("${store.macName} unpaired this phone") }
}
