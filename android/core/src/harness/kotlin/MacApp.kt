import app.tandem.core.*
import java.io.File
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/** The packaged, sandboxed Mac app (test build), driven over stdin. */
class MacApp(app: String) {
    private val p = ProcessBuilder("$app/Contents/MacOS/Tandem").redirectError(ProcessBuilder.Redirect.DISCARD).start()
    private val lines = LinkedBlockingQueue<String>()
    var last = ""
    init { thread(isDaemon = true) { p.inputStream.bufferedReader().forEachLine(lines::add) } }
    fun say(s: String) { p.outputStream.write((s + "\n").toByteArray()); p.outputStream.flush() }
    fun until(vararg want: String, seconds: Long = 8): String? {
        val end = System.nanoTime() + seconds * 1_000_000_000
        if (want.all { it in last }) return last
        while (true) { last = lines.poll(end - System.nanoTime(), TimeUnit.NANOSECONDS) ?: return null; if (want.all { it in last }) return last }
    }
    fun stop() { p.destroy(); p.waitFor() }
}

fun app(path: String) {
    val tag = "tandem-check-${System.nanoTime()}"
    var m = MacApp(path)
    fun port() = Regex("port=([1-9]\\d*)").find(m.last)!!.groupValues[1].toInt()
    m.until("STATE", "wifi=false"); while (Regex("port=[1-9]").find(m.last) == null) { m.last = ""; m.until("STATE") ?: break }
    if ("paired=true" in m.last) { m.say("unpair"); m.until("paired=false") }
    fun tap() = java.net.Socket("127.0.0.1", port()).let { it.soTimeout = 8000; Tap(it) }
    fun code(): PairingCode { m.last = ""; m.say("pair"); val l = m.until("tandem://pair")!!; return PairingCode.parse(Regex("tandem://[^\"]+").find(l)!!.value)!! }

    check("app refuses pairing when no code is shown", fails { Handshake.initiate(tap(), Handshake.PAIR, randomBytes(32)) })
    val c1 = code(); val r1 = Handshake.initiate(tap(), Handshake.PAIR, c1.secret)
    val shown = m.until("confirming")
    check("Mac asks to confirm the same digits", shown != null && r1.checkCode in shown, shown)
    check("QR code works only once", fails { Handshake.initiate(tap(), Handshake.PAIR, c1.secret) })
    m.say("no"); check("refusing on the Mac stops pairing", fails { Session.awaitPairOk(r1.channel) } && m.until("paired=false", "pairing=idle") != null)
    check("key from a refused pairing does not work", fails { Handshake.initiate(tap(), Handshake.LINK, r1.newLinkKey) })

    val c2 = code(); val r2 = Handshake.initiate(tap(), Handshake.PAIR, c2.secret); m.until("confirming"); m.say("yes")
    Session.awaitPairOk(r2.channel); val key = r2.newLinkKey
    val phone = Phone(); var s = Session(r2.channel, false, phone); thread(isDaemon = true) { s.run("OnePlus 12") }
    check("pairing succeeds and the phone's name appears", m.until("paired=true", "wifi=true", "phone=OnePlus 12") != null, m.last)
    val t0 = System.nanoTime(); s.sendFile("$tag.txt", 5, "hello".byteInputStream()) {}; println("      first file took ${(System.nanoTime() - t0) / 1_000_000} ms")
    m.say("take $tag.txt"); val took = m.until("TOOK")
    check("sandboxed app saves the file, quarantined", took == "TOOK 2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824 quarantined=true", took); m.last = ""
    val other = File("DESIGN.md").absoluteFile; m.say("read ${other.path}")
    check("sandbox blocks reading other files", other.canRead() && m.until("READ") == "READ blocked"); m.last = ""

    m.stop(); m = MacApp(path); m.until("STATE", "paired=true"); while (Regex("port=[1-9]").find(m.last) == null) { m.last = ""; m.until("STATE") ?: break }
    check("key survives a restart through the keychain", "paired=true" in m.last, m.last)
    val p2 = Phone(); s = Session(Handshake.initiate(tap(), Handshake.LINK, key).channel, false, p2); thread(isDaemon = true) { s.run("OnePlus 12") }
    check("phone reconnects without pairing again", m.until("wifi=true") != null)
    m.say("unpair"); check("unpairing tells the phone", p2.unpaired.poll(5, TimeUnit.SECONDS) != null); m.until("paired=false")
    check("old key stops working after unpairing", fails { Handshake.initiate(tap(), Handshake.LINK, key) })
    m.stop()
}
