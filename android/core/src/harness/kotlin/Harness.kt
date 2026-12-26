import app.tandem.core.*
import java.io.File
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.file.Files
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlin.system.exitProcess

val rnd = SecureRandom()
var failures = 0
var passes = 0
var viaBluetooth = false   // use the Mac's Bluetooth stream code, with Bluetooth-sized pieces
fun check(name: String, ok: Boolean, detail: Any? = "") {
    if (ok) passes++ else { failures++; println("FAIL  $name  $detail") }
    if (ok) println("ok    $name")
}
fun randomBytes(n: Int) = ByteArray(n).also(rnd::nextBytes)
fun ByteArray.hex() = joinToString("") { "%02x".format(it) }
fun File.sha() = MessageDigest.getInstance("SHA-256").run { inputStream().use { i -> val b = ByteArray(1 shl 16); while (true) { val n = i.read(b); if (n < 0) break; update(b, 0, n) } }; digest().hex() }
fun Long.be() = ByteArray(8) { (this ushr (56 - 8 * it)).toByte() }
fun fails(f: () -> Unit) = try { f(); false } catch (_: Exception) { true }

/** The real Mac code, running as a separate process. */
class Mac(bin: String, val link: ByteArray = randomBytes(32), pairing: ByteArray? = null, bt: Boolean = viaBluetooth) {
    val dir: File = Files.createTempDirectory("tandem-test").toFile()
    private val p = ProcessBuilder(listOf(bin, link.hex(), pairing?.hex() ?: "-", dir.path) + if (bt || viaBluetooth) listOf("bt") else listOf())
        .redirectError(ProcessBuilder.Redirect.INHERIT).start()
    private val lines = LinkedBlockingQueue<String>()
    val port: Int
    val ids: String
    init {
        thread(isDaemon = true) { p.inputStream.bufferedReader().forEachLine(lines::add) }
        val first = listOf(lines.poll(10, TimeUnit.SECONDS)!!, lines.poll(10, TimeUnit.SECONDS)!!)
        port = first.first { it.startsWith("PORT") }.substring(5).toInt(); check(port > 0) { "listener did not start: $first" }
        ids = first.first { it.startsWith("IDS") }
    }
    fun say(s: String) { p.outputStream.write((s + "\n").toByteArray()); p.outputStream.flush() }
    fun expect(prefix: String, seconds: Long = 8): String? {
        val end = System.nanoTime() + seconds * 1_000_000_000
        while (true) {
            val l = lines.poll(end - System.nanoTime(), TimeUnit.NANOSECONDS) ?: return null
            if (l.startsWith(prefix)) return l
        }
    }
    fun socket() = Socket().apply { connect(InetSocketAddress("127.0.0.1", this@Mac.port), 3000); soTimeout = 8000; tcpNoDelay = true }
    fun files() = dir.list()!!.toSet()
    fun stop() { p.destroy(); dir.deleteRecursively() }
}

/** A network attacker who sees and can change every write. Index counts writes from 0. */
class Tap(private val s: Socket, val onWrite: (Int, ByteArray) -> List<ByteArray> = { _, b -> listOf(b) },
          val onRead: (Int, ByteArray) -> ByteArray = { _, b -> b }) : ByteStream {
    private val inner = IoByteStream(s.getInputStream(), s.getOutputStream(), s)
    val sent = mutableListOf<ByteArray>()
    private var w = 0; private var r = 0
    override fun read(count: Int) = onRead(r++, inner.read(count))
    override fun write(data: ByteArray) { sent += data; onWrite(w++, data).forEach { b -> if (!viaBluetooth) inner.write(b) else for (i in b.indices step 509) inner.write(b.copyOfRange(i, minOf(i + 509, b.size))) } }
    override fun close() = inner.close()
}

class Phone(private val dir: File? = null) : SessionHandler {
    val clips = LinkedBlockingQueue<Pair<String, Long>>()
    val hello = LinkedBlockingQueue<String>()
    val received = LinkedBlockingQueue<Pair<String, Boolean>>()
    val unpaired = LinkedBlockingQueue<Unit>()
    override fun onHello(s: Session, name: String) { hello += name }
    override fun onClip(s: Session, text: String, seq: Long) { clips += text to seq }
    override fun onOffer(s: Session, id: Long, name: String, size: Long): FileSink? = dir?.let {
        val f = File(it, name); val o = f.outputStream()
        object : FileSink {
            override fun write(data: ByteArray, offset: Int, length: Int) = o.write(data, offset, length)
            override fun finish() = o.close()
            override fun abort() { o.close(); f.delete() }
        }
    }
    override fun onReceiving(s: Session, id: Long, name: String, received: Long, size: Long) {}
    override fun onReceived(s: Session, id: Long, name: String, ok: Boolean) { received += name to ok }
    override fun onUnpaired(s: Session) { unpaired += Unit }
}

fun Mac.connect(tap: Tap = Tap(socket()), mode: Byte = Handshake.LINK, key: ByteArray = link) = Handshake.initiate(tap, mode, key)
fun Mac.session(phone: Phone, bt: Boolean = false): Session {
    val s = Session(connect().channel, bt, phone)
    thread(isDaemon = true) { s.run("Test Phone") }
    phone.hello.poll(5, TimeUnit.SECONDS) ?: error("no hello")
    return s
}
/** Bytes the Mac sends back before closing, or -1 if it never closes. */
fun Mac.probe(data: ByteArray): Int = socket().use { s ->
    s.getOutputStream().write(data); s.getOutputStream().flush()
    try { s.getInputStream().readAllBytes().size } catch (e: java.net.SocketTimeoutException) { -1 } catch (_: Exception) { 0 }
}

fun handshake(bin: String) {
    val mac = Mac(bin)
    val a = Tap(mac.socket()); val r1 = mac.connect(a)
    check("Kotlin and Swift complete the hybrid handshake", mac.expect("OK 0") != null)
    val r2 = mac.connect(); mac.expect("OK 0")
    check("every connection has new keys", !r1.newLinkKey.contentEquals(r2.newLinkKey))
    check("Bluetooth IDs match on both sides", mac.ids.uppercase() == "IDS ${BluetoothIds.service(mac.link, 20809)} ${BluetoothIds.port(mac.link, 20809)}".uppercase(), mac.ids)
    check("Bluetooth IDs change daily", BluetoothIds.service(mac.link, 20809) != BluetoothIds.service(mac.link, 20810))

    check("wrong key is refused", fails { mac.connect(key = randomBytes(32)) } && mac.expect("REFUSED") != null)
    val stranger = Tap(mac.socket(), onWrite = { _, b -> listOf(b) })
    fails { Handshake.initiate(stranger, Handshake.LINK, randomBytes(32)) }
    check("a stranger gets no reply at all", mac.probe(stranger.sent[0]) == 0)
    check("random bytes get no reply", mac.probe(randomBytes(1697)) == 0)
    check("HTTP request gets no reply and is dropped", mac.probe("GET / HTTP/1.1\r\n\r\n".toByteArray()) == 0)
    check("silent connection is dropped", mac.probe(ByteArray(0)) == 0)
    check("link key does not work for pairing", fails { mac.connect(mode = Handshake.PAIR) })
    check("unknown mode is refused", fails { mac.connect(mode = 7) })

    // Replay a complete recorded phone-to-Mac session.
    while (mac.expect("REFUSED", 1) != null) {}
    val replay = mac.socket(); val bytes = a.sent.fold(ByteArray(0)) { x, y -> x + y }
    replay.getOutputStream().write(bytes)
    check("replayed session is refused", mac.expect("REFUSED") != null); replay.close()

    // Flip one random bit in every field of every handshake message.
    val m1 = mapOf("mode" to 0..0, "nonce" to 1..32, "commit" to 33..64, "x25519" to 65..96, "ml-kem key" to 97..1664, "mac" to 1665..1696)
    val m2 = mapOf("nonce" to 0..31, "x25519" to 32..62, "ml-kem ciphertext" to 64..1631, "mac" to 1632..1663)
    val m3 = mapOf("reveal" to 0..31, "mac" to 32..63)
    fun flip(b: ByteArray, r: IntRange) = b.clone().also { val i = r.first + rnd.nextInt(r.count()); it[i] = (it[i].toInt() xor (1 shl rnd.nextInt(7))).toByte() }
    for ((f, r) in m1) check("tampered message 1 $f is refused", (1..5).all { fails { mac.connect(Tap(mac.socket(), onWrite = { i, b -> listOf(if (i == 0) flip(b, r) else b) })) } })
    for ((f, r) in m2) check("tampered message 2 $f is refused by phone", (1..5).all { fails { mac.connect(Tap(mac.socket(), onRead = { i, b -> if (i == 0) flip(b, r) else b })) } })
    while (mac.expect("OK", 1) != null) {}
    for ((f, r) in m3) { mac.connect(Tap(mac.socket(), onWrite = { i, b -> listOf(if (i == 1) flip(b, r) else b) })); check("tampered message 3 $f is refused by Mac", mac.expect("OK", 1) == null) }

    val idle = List(100) { mac.socket() }
    check("100 idle connections do not lock out the phone", !fails { mac.connect() }); idle.forEach { it.close() }
    mac.stop()
}

fun records(bin: String) {
    val mac = Mac(bin)
    // Writes 0 and 1 are the handshake. The attacker acts on the records after that.
    fun attack(name: String, change: (Int, ByteArray) -> List<ByteArray>) {
        val c = mac.connect(Tap(mac.socket(), onWrite = { i, b -> if (i < 2) listOf(b) else change(i - 2, b) })).channel
        mac.expect("OK 0")
        fails { for (k in 1L..4L) c.send(byteArrayOf(Session.CLIP) + k.be() + 1 + "m$k".toByteArray()) }
        val seen = mutableListOf<String>(); while (true) { val l = mac.expect("", 5) ?: break; if (l == "ENDED") break; seen += l }
        val clips = seen.filter { it.startsWith("CLIP") }.map { it.split(" ")[1] }
        check(name, clips == listOf("1"), seen)
        c.close()
    }
    attack("changed ciphertext ends the link") { i, b -> listOf(if (i == 1) b.clone().also { it[9] = (it[9] + 1).toByte() } else b) }
    attack("changed length ends the link") { i, b -> listOf(if (i == 1) b.clone().also { it[3] = (it[3] - 1).toByte() } else b) }
    attack("changed tag ends the link") { i, b -> listOf(if (i == 1) b.clone().also { it[b.size - 1] = (it[b.size - 1] + 1).toByte() } else b) }
    attack("replayed record ends the link") { i, b -> if (i == 0) listOf(b, b) else listOf(b) }
    attack("dropped record ends the link") { i, b -> if (i == 1) listOf() else listOf(b) }
    var held: ByteArray? = null
    attack("reordered records end the link") { i, b -> when (i) { 1 -> { held = b; listOf() } 2 -> listOf(b, held!!) else -> listOf(b) } }
    attack("oversized length ends the link") { i, b -> listOf(if (i == 1) byteArrayOf(0x7f, -1, -1, -1) + b.drop(4) else b) }
    attack("zero length ends the link") { i, b -> listOf(if (i == 1) ByteArray(4) + b.drop(4) else b) }

    val c = mac.connect(Tap(mac.socket(), onRead = { i, b -> if (i == 4) b.clone().also { it[0] = (it[0] + 1).toByte() } else b })).channel
    c.receive(); mac.say("clip " + Base64.getEncoder().encodeToString("x".toByteArray()))
    check("phone rejects a changed record from the Mac", fails { c.receive() })
    mac.stop()
}

fun clipboard(bin: String) {
    val mac = Mac(bin); val phone = Phone(); val s = mac.session(phone)
    val enc = Base64.getEncoder()
    val big = "é".repeat((1 shl 19))
    for ((n, t) in listOf("text" to "hello", "emoji and scripts" to "👩🏽‍⚕️ مرحبا 日本語 \u0000 \r\n", "empty" to "", "60 KB edge" to "a".repeat(60 * 1024), "1 MB" to big)) {
        s.sendClip(t, System.nanoTime())
        check("phone to Mac: $n", mac.expect("CLIP")?.split(" ")?.getOrNull(2) == enc.encodeToString(t.toByteArray()))
        if (t.isNotEmpty()) { mac.say("clip " + enc.encodeToString(t.toByteArray())); check("Mac to phone: $n", phone.clips.poll(8, TimeUnit.SECONDS)?.first == t) }
    }
    check("over 1 MB is refused locally", fails { s.sendClip(big + "a", 1) })
    val g = ClipGate()
    check("second copy and older text are dropped", g.isNew(5) && !g.isNew(5) && !g.isNew(4) && g.isNew(6))
    mac.say("unpair"); check("unpair reaches the phone", phone.unpaired.poll(5, TimeUnit.SECONDS) != null)

    fun evil(name: String, m: ByteArray) { val c = mac.connect().channel; mac.expect("OK 0"); c.send(m); check(name, mac.expect("ENDED") != null); c.close() }
    evil("unknown message type ends the link", byteArrayOf(99))
    evil("phone cannot send PAIR_OK", byteArrayOf(Session.PAIR_OK))
    evil("invalid UTF-8 ends the link", byteArrayOf(Session.CLIP) + 1L.be() + 1 + byteArrayOf(-1, -2))
    evil("short message ends the link", byteArrayOf(Session.CLIP, 1, 2))
    evil("bad flag ends the link", byteArrayOf(Session.CLIP) + 1L.be() + 2)
    val c = mac.connect().channel; mac.expect("OK 0")
    fails { for (i in 0..20) c.send(byteArrayOf(Session.CLIP) + 9L.be() + 0 + ByteArray(60000)) }
    check("endless text ends the link", mac.expect("ENDED") != null)
    mac.stop()
}

fun files(bin: String) {
    val mac = Mac(bin); val out = Files.createTempDirectory("tandem-phone").toFile(); val phone = Phone(out); val s = mac.session(phone)
    val src = Files.createTempDirectory("tandem-src").toFile()
    for (size in listOf(0, 1, 60 * 1024, 60 * 1024 + 1, 300_000_000)) {
        val f = File(src, "f$size.bin"); f.outputStream().use { o -> var left = size; while (left > 0) { val n = minOf(left, 1 shl 20); o.write(randomBytes(n)); left -= n } }
        val t = System.nanoTime(); f.inputStream().use { s.sendFile(f.name, f.length(), it) {} }; val ms = (System.nanoTime() - t) / 1_000_000
        check("phone to Mac, $size bytes" + if (size > 1e6) " (${size / 1000 / maxOf(ms, 1)} MB/s on this Mac)" else "", File(mac.dir, f.name).let { it.exists() && it.sha() == f.sha() })
        mac.say("file ${f.path}"); val got = phone.received.poll(40, TimeUnit.SECONDS)
        check("Mac to phone, $size bytes", got == (f.name to true) && File(out, f.name).sha() == f.sha(), got)
    }
    val quarantine = ProcessBuilder("/usr/bin/xattr", "-p", "com.apple.quarantine", File(mac.dir, "f1.bin").path).start().inputStream.bufferedReader().readText()
    check("received files are quarantined", quarantine.startsWith("0081;"), quarantine)

    // Text still gets through while a large file is moving.
    val big = File(src, "f300000000.bin")
    val sender = thread { big.inputStream().use { s.sendFile("during.bin", big.length(), it) {} } }
    Thread.sleep(150); val t0 = System.nanoTime(); s.sendClip("quick", System.nanoTime())
    val clip = mac.expect("CLIP"); val busy = sender.isAlive
    check("text gets through during a transfer (${(System.nanoTime() - t0) / 1_000_000} ms)", clip != null && busy); sender.join()

    val two = List(4) { i -> thread { "file $i".toByteArray().let { b -> s.sendFile("p$i.txt", b.size.toLong(), b.inputStream()) {} } } }; two.forEach { it.join() }
    check("four files at once", (0..3).all { File(mac.dir, "p$it.txt").readText() == "file $it" })
    check("a file that shrinks while sending is cancelled", fails { s.sendFile("short.bin", 100, ByteArray(50).inputStream()) {} } && !File(mac.dir, "short.bin").exists())
    s.sendFile("after.txt", 2, "ok".byteInputStream()) {}
    check("the link still works after a cancelled file", File(mac.dir, "after.txt").exists())
    s.close(); src.deleteRecursively(); out.deleteRecursively(); mac.stop()

    val b = Mac(bin, bt = true); val bs = b.session(Phone(), bt = false)   // a phone that ignores the Bluetooth limit
    check("Mac refuses files over 2 MB on Bluetooth", fails { bs.sendFile("x", (2L shl 20) + 1, ByteArray((2 shl 20) + 1).inputStream()) {} })
    b.stop()
}

fun hostile(bin: String) {
    val mac = Mac(bin); val s = mac.session(Phone())
    val outside = Files.createTempDirectory("tandem-outside").toFile(); val victim = File(outside, "victim").apply { writeText("original") }
    Files.createSymbolicLink(File(mac.dir, "link.txt").toPath(), victim.toPath())
    File(mac.dir, "mine.txt").writeText("original")
    val around = mac.dir.parentFile.list()!!.toSet()
    val names = listOf("../escape", "../../../../etc/passwd", "/etc/passwd", "..", ".", "", "   ", ".zshrc", "...hidden", "a/b/c", "a\\b", "a:b", "nul\u0000byte", "line\nbreak",
        "invoice\u202Egpj.exe", "x".repeat(900), "é".repeat(400) + ".pdf", "~", "~/Library/x", ".tandem-x.part", "mine.txt", "link.txt", "MINE.TXT")
    for (n in names) s.sendFile(n, 4, "evil".byteInputStream()) {}
    val made = mac.files()
    check("every hostile name lands in the folder", made.size == names.size + 2, "${made.size} ${names.size + 2} $made")
    check("nothing is created outside the folder", mac.dir.parentFile.list()!!.filter { "escape" in it }.isEmpty(), around.size)
    check("no hidden files", made.none { it.startsWith(".") }, made.filter { it.startsWith(".") })
    check("no invisible or control characters", made.none { m -> m.any { it.isISOControl() || it == '\u202E' } })
    check("existing file is not replaced", File(mac.dir, "mine.txt").readText() == "original")
    check("symbolic link is not followed", victim.readText() == "original")

    fun evil(name: String, vararg m: ByteArray) {
        val before = mac.files(); val c = mac.connect().channel; mac.expect("OK 0")
        fails { m.forEach(c::send) }
        val ended = mac.expect("ENDED") != null; c.close()
        check(name, ended && mac.files() == before, (mac.files() - before))
    }
    fun offer(id: Long, size: Long) = byteArrayOf(Session.FILE_OFFER) + id.be() + size.be() + "evil.bin".toByteArray()
    fun data(id: Long, off: Long, n: Int) = byteArrayOf(Session.FILE_DATA) + id.be() + off.be() + ByteArray(n)
    evil("skipping ahead in a file leaves nothing behind", offer(1, 100), data(1, 50, 10))
    evil("sending more than promised leaves nothing behind", offer(1, 10), data(1, 0, 11))
    evil("ending early leaves nothing behind", offer(1, 10), data(1, 0, 5), byteArrayOf(Session.FILE_END) + 1L.be())
    evil("reusing a transfer ID ends the link", offer(1, 10), offer(1, 10))
    evil("oversized name ends the link", byteArrayOf(Session.FILE_OFFER) + 1L.be() + 1L.be() + ByteArray(1025) { 65 })
    check("a file larger than the disk is refused", fails { s.sendFile("huge", Long.MAX_VALUE, ByteArray(10).inputStream()) {} })
    val c = mac.connect().channel; mac.expect("OK 0"); val before = mac.files()
    c.send(offer(5, 1000)); c.send(data(5, 0, 500)); Thread.sleep(300); c.close(); mac.expect("ENDED")
    check("a lost connection leaves no partial file", mac.files() == before)
    outside.deleteRecursively(); mac.stop()
}

fun pairing(bin: String) {
    val secret = randomBytes(32); val mac = Mac(bin, pairing = secret)
    val r = mac.connect(mode = Handshake.PAIR, key = secret)
    val ok = mac.expect("OK 1")!!.split(" ")
    check("both show the same six digits (${r.checkCode})", ok[2] == r.checkCode && r.checkCode.length == 6)
    check("both derive the same link key", ok[3] == r.newLinkKey.hex())
    check("link key is not the QR secret", ok[3] != secret.hex())
    check("phone accepts the Mac's confirmation", !fails { Session.awaitPairOk(r.channel) })
    check("QR secret does not work as a link key", fails { mac.connect(key = secret) })
    // Someone who photographed the QR code sits in the middle: the digits differ.
    val m = mac.connect(mode = Handshake.PAIR, key = secret); mac.expect("OK 1")
    check("a second session shows different digits", m.checkCode != r.checkCode)
    val s64 = Base64.getUrlEncoder().withoutPadding().encodeToString(secret)
    val good = PairingCode.parse("tandem://pair?v=1&s=$s64&h=192.168.1.5:47823,10.0.0.2:47823")
    check("QR text is read", good != null && good.secret.contentEquals(secret) && good.hosts.size == 2)
    check("malformed QR text is refused", listOf("", "https://evil.example", "tandem://pair?v=2&s=$s64&h=", "tandem://pair?v=1&s=${s64.drop(1)}&h=", "tandem://pair?v=1&s=$s64&h=evil.com:80").all { PairingCode.parse(it) == null })
    check("bad addresses in a QR code are skipped", PairingCode.parse("tandem://pair?v=1&s=$s64&h=999.1.1.1:5,1.2.3.4:99999,1.2.3:4")?.hosts?.isEmpty() == true)
    mac.stop()
}

fun main(args: Array<String>) {
    val suites = mapOf("handshake" to ::handshake, "records" to ::records, "clipboard" to ::clipboard, "files" to ::files, "hostile" to ::hostile, "pairing" to ::pairing, "app" to ::app)
    viaBluetooth = args[0].endsWith("-bt")
    for ((n, f) in suites) if (args[0].removeSuffix("-bt") == n) try { f(args[1]) } catch (e: Throwable) { failures++; println("FAIL  $n crashed: $e"); e.printStackTrace(System.out) }
    if (passes == 0) { failures++; println("FAIL  ${args[0]}: no checks ran") }
    println("RESULT ${args[0]}: $passes passed, $failures failed")
    exitProcess(if (failures == 0) 0 else 1)
}
