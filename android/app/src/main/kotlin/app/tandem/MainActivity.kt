package app.tandem

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.MediaStore
import android.provider.Settings
import android.text.TextUtils
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import app.tandem.core.Handshake
import app.tandem.core.PairingCode
import app.tandem.core.SecureChannel
import app.tandem.core.Session
import kotlin.concurrent.thread

class MainActivity : Activity() {
    private sealed interface Pairing {
        data object None : Pairing
        data object Connecting : Pairing
        class Check(val code: String) : Pairing
        class Failed(val why: String) : Pairing
    }
    private var pairing: Pairing = Pairing.None
    private var attempt = 0
    @Volatile private var channel: SecureChannel? = null
    private lateinit var page: LinearLayout
    private val render: () -> Unit = { draw() }
    private var afterPermission: (() -> Unit)? = null

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        page = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        val scroll = ScrollView(this).apply { isFillViewport = true; addView(page) }
        scroll.setOnApplyWindowInsetsListener { _, i ->
            val s = i.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
            page.setPadding(dp(20) + s.left, dp(24) + s.top, dp(20) + s.right, dp(24) + s.bottom); i
        }
        setContentView(scroll)
        LinkService.start(this)
        if (b == null) handle(intent)
    }

    override fun onNewIntent(i: Intent) { super.onNewIntent(i); handle(i) }
    private fun handle(i: Intent) {
        if (i.action == PICK && Link.store.isPaired) pick()
        if (i.action == PICK_PHOTOS && Link.store.isPaired) pickPhotos()
        // Test builds only. Release builds remove these lines.
        if (BuildConfig.DEBUG) i.getStringExtra("pair")?.let(::pair)
        if (BuildConfig.DEBUG && i.hasExtra("probe")) android.util.Log.i("TandemProbe", "refresh " + try { android.bluetooth.BluetoothGatt::class.java.getMethod("refresh"); "available" } catch (e: Exception) { "missing" })
    }

    override fun onStart() { super.onStart(); Link.listeners += render; if (!Link.isConnected) { LinkService.start(this); Link.nudge() }; draw() }
    override fun onStop() { Link.listeners -= render; super.onStop() }
    override fun onDestroy() { attempt++; channel?.close(); super.onDestroy() }

    // Pairing

    private fun linkPermissions() = listOfNotNull(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT,
        Manifest.permission.ACCESS_LOCAL_NETWORK.takeIf { Build.VERSION.SDK_INT >= 37 }, Manifest.permission.POST_NOTIFICATIONS)

    private fun ask(permissions: List<String>, then: () -> Unit) {
        val missing = permissions.filterNot(Link.connector::has)
        if (missing.isEmpty()) then() else { afterPermission = then; requestPermissions(missing.toTypedArray(), 1) }
    }

    override fun onRequestPermissionsResult(code: Int, p: Array<out String>, r: IntArray) { afterPermission?.also { afterPermission = null }?.invoke(); draw() }

    private fun scan() = ask(linkPermissions() + Manifest.permission.CAMERA) {
        if (Link.connector.has(Manifest.permission.CAMERA)) @Suppress("DEPRECATION") startActivityForResult(Intent(this, ScanActivity::class.java), SCAN)
        else Link.say("Allow the camera to scan the code")
    }

    private fun pair(text: String) {
        val code = PairingCode.parse(text) ?: return
        val mine = ++attempt
        pairing = Pairing.Connecting; draw()
        fun show(p: Pairing) = runOnUiThread { if (mine == attempt) { pairing = p; draw() } }
        thread(name = "tandem-pair") {
            try {
                val found = try { Link.connector.wifi(Handshake.PAIR, code.secret, code.hosts) } catch (_: Exception) { null }   // Bluetooth may still work
                val r = found?.first ?: Link.connector.bluetooth(Handshake.PAIR, code.secret)
                if (r == null) { show(Pairing.Failed("Your Mac could not be reached. Scan a new code to try again.\n\nWi-Fi: ${Link.connector.wifiNote}\n\nBluetooth: ${Link.connector.bluetoothNote}")); return@thread }
                if (mine != attempt) { r.channel.close(); return@thread }
                channel = r.channel
                show(Pairing.Check(r.checkCode))
                Session.awaitPairOk(r.channel)
                if (mine != attempt) return@thread
                Link.paired(r.newLinkKey, found?.second)
                r.channel.close()
                show(Pairing.None)
            } catch (_: Exception) { show(Pairing.Failed("Pairing was not confirmed on your Mac. Scan a new code to try again.")) } finally { channel = null }
        }
    }

    private fun cancelPairing() { attempt++; channel?.close(); pairing = Pairing.None; draw() }

    // Files

    /** Android's own photo picker. Tandem only gets the photos that are chosen, so it needs no permission. */
    private fun pickPhotos() {
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(Intent(MediaStore.ACTION_PICK_IMAGES).setType("image/*").putExtra(MediaStore.EXTRA_PICK_IMAGES_MAX, MediaStore.getPickImagesMaxLimit()), FILES)
        } catch (_: ActivityNotFoundException) { pick() }
    }

    private fun pick() {
        @Suppress("DEPRECATION")
        startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).setType("*/*").addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true), FILES)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(request: Int, result: Int, data: Intent?) {
        if (result != RESULT_OK || data == null) return
        if (request == SCAN) data.getStringExtra("code")?.let(::pair)
        if (request == FILES) {
            val c = data.clipData
            val uris = if (c != null) (0 until c.itemCount).map { c.getItemAt(it).uri } else listOfNotNull(data.data)
            // Keeps access if this screen closes before the files are sent.
            uris.forEach { try { contentResolver.takePersistableUriPermission(it, Intent.FLAG_GRANT_READ_URI_PERMISSION) } catch (_: SecurityException) {} }
            Link.sendFiles(uris)
        }
    }

    // Drawing

    private fun draw() {
        page.removeAllViews()
        page.fill()
    }

    private fun LinearLayout.fill() {
        text("Tandem", 28f, bold = true).also { it.isAccessibilityHeading = true }
        space(20)
        when (val p = pairing) {
            is Pairing.Connecting -> card {
                text("Connecting to your Mac", 20f, bold = true); space(16)
                addView(ProgressBar(context)); space(16); button("Cancel", primary = false) { cancelPairing() }
            }
            is Pairing.Check -> card {
                text("Does your Mac show this number?", 20f, bold = true); space(12)
                text("${p.code.take(3)} ${p.code.drop(3)}", 48f, bold = true).apply { gravity = Gravity.CENTER; contentDescription = p.code.toList().joinToString(" ") }
                space(12); text("If it does, choose Yes, pair on your Mac. If not, cancel.", 16f, R.color.quiet); space(16)
                button("Cancel", primary = false) { cancelPairing() }
            }
            is Pairing.Failed -> { card(R.color.soft) { text(p.why, 16f) }; space(16); start() }
            Pairing.None -> if (Link.store.isPaired) home() else start()
        }
    }

    private fun LinearLayout.start() = card {
        text("Pair your Mac", 20f, bold = true); space(8)
        text("On your Mac, open Tandem from the menu bar and choose Show code.", 16f, R.color.quiet); space(20)
        button("Scan code") { scan() }
    }

    private fun LinearLayout.home() {
        card {
            text(Link.store.macName, 20f, bold = true); space(4)
            text(Link.status, 16f, if (Link.isConnected) R.color.accent else R.color.quiet)
            if (Link.wifi == null && Link.bluetooth != null) { space(8); text("Copied text works now. Files over 2 MB wait for Wi-Fi.", 14f, R.color.quiet) }
            if (Link.wifi == null && Link.connector.wifiNote.isNotEmpty()) { space(8); text("Wi-Fi: ${Link.connector.wifiNote}", 14f, R.color.quiet) }
            if (Link.bluetooth == null && Link.connector.bluetoothNote.isNotEmpty()) { space(8); text("Bluetooth: ${Link.connector.bluetoothNote}", 14f, R.color.quiet) }
            space(20)
            if (!Link.isConnected) { button("Try again now") { LinkService.start(context); Link.nudge(); Link.say("Looking for your Mac") }; space(10) }
            button("Send photos") { pickPhotos() }; space(10)
            button("Send files", primary = false) { pick() }; space(10)
            button("Send clipboard", primary = false) { startActivity(Intent(context, ClipboardActivity::class.java)) }
        }
        if (Link.transfers.isNotEmpty()) {
            space(16)
            card { Link.transfers.forEachIndexed { i, t -> if (i > 0) space(16); transfer(t) } }
        }
        val missing = linkPermissions().filterNot(Link.connector::has)
        val limited = !getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(packageName)
        if (missing.isNotEmpty() || limited) {
            space(16)
            card(R.color.soft) {
                text("Stay connected", 18f, bold = true); space(6)
                if (missing.isNotEmpty()) {
                    text("Tandem needs nearby devices to reach your Mac, and notifications for its quick actions.", 15f); space(12)
                    button("Allow") {
                        if (missing.any(::shouldShowRequestPermissionRationale) || !asked) { asked = true; ask(missing) { Link.nudge() } }
                        else startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, android.net.Uri.fromParts("package", packageName, null)))
                    }
                } else {
                    text("Your phone may close Tandem to save battery. Find Tandem in the list and choose the option that lets it run.", 15f); space(12)
                    button("Open battery settings") { startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)) }
                }
            }
        }
        space(16)
        card {
            text("Copy to your Mac from any app", 18f, bold = true); space(6)
            text("Select text and choose Copy to Mac. It may be behind the three dots.\n\nOr copy as usual, then tap Send clipboard in Tandem's notification, or the Clipboard to Mac tile in Quick Settings.\n\nText you copy on your Mac arrives here by itself.", 15f, R.color.quiet)
        }
        space(16)
        button("Unpair ${Link.store.macName}", primary = false) {
            AlertDialog.Builder(this@MainActivity).setTitle("Unpair ${Link.store.macName}?").setMessage("You will need to scan a new code to connect again.")
                .setNegativeButton("Keep", null).setPositiveButton("Unpair") { _, _ -> Link.unpair() }.show()
        }
    }

    private var asked = false

    private fun LinearLayout.transfer(t: Transfer) {
        val failed = t.state == Transfer.State.FAILED
        val row = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        row.text((if (t.outgoing) "↑  " else "↓  ") + t.name, 16f).apply { isSingleLine = true; ellipsize = TextUtils.TruncateAt.MIDDLE; contentDescription = (if (t.outgoing) "Sending " else "Receiving ") + t.name }
        if (t.state == Transfer.State.MOVING) row.addView(ProgressBar(context, null, android.R.attr.progressBarStyleHorizontal).apply { max = 100; progress = (t.fraction * 100).toInt(); progressTintList = ColorStateList.valueOf(getColor(R.color.accent)) },
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(16)))
        else row.text(t.note, 14f, if (failed) R.color.alert else R.color.quiet)
        val uri = t.uri
        if (!t.outgoing && t.state == Transfer.State.DONE && uri != null) row.setOnClickListener {
            try { startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(uri, contentResolver.getType(uri)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)) } catch (_: Exception) { Link.say("No app can open this file") }
        }
        addView(row, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
    }

    private fun dp(n: Int) = (n * resources.displayMetrics.density).toInt()
    private fun LinearLayout.text(s: String, size: Float, color: Int = R.color.ink, bold: Boolean = false) = TextView(context).apply {
        text = s; textSize = size; setTextColor(getColor(color)); if (bold) typeface = Typeface.create(Typeface.DEFAULT, 600, false)
    }.also { addView(it, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)) }

    private fun LinearLayout.space(n: Int) = addView(View(context), LinearLayout.LayoutParams(1, dp(n)))

    private fun rounded(color: Int, radius: Int) = GradientDrawable().apply { setColor(getColor(color)); cornerRadius = dp(radius).toFloat() }

    private fun LinearLayout.card(color: Int = R.color.card, fill: LinearLayout.() -> Unit) =
        addView(LinearLayout(context).apply { orientation = LinearLayout.VERTICAL; background = rounded(color, 24); setPadding(dp(20), dp(20), dp(20), dp(20)); fill() },
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))

    private fun LinearLayout.button(label: String, primary: Boolean = true, click: () -> Unit) =
        text(label, 16f, if (primary) R.color.on_accent else R.color.accent, bold = true).apply {
            gravity = Gravity.CENTER; minHeight = dp(52)
            background = RippleDrawable(ColorStateList.valueOf(0x33888888), rounded(if (primary) R.color.accent else R.color.soft, 26), null)
            accessibilityDelegate = object : View.AccessibilityDelegate() {
                override fun onInitializeAccessibilityNodeInfo(v: View, i: android.view.accessibility.AccessibilityNodeInfo) { super.onInitializeAccessibilityNodeInfo(v, i); i.className = "android.widget.Button" }
            }
            setOnClickListener { click() }
        }

    companion object { const val PICK = "app.tandem.PICK"; const val PICK_PHOTOS = "app.tandem.PICK_PHOTOS"; private const val SCAN = 1; private const val FILES = 2 }
}
