package app.tandem

import android.app.Activity
import android.app.PendingIntent
import android.content.ClipboardManager
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.service.quicksettings.TileService

/** Android lets an app read the clipboard only while it is in front, so this comes to the front for a moment. */
class ClipboardActivity : Activity() {
    private var done = false
    override fun onWindowFocusChanged(focused: Boolean) {
        super.onWindowFocusChanged(focused)
        if (!focused || done) return
        done = true
        val clip = getSystemService(ClipboardManager::class.java).primaryClip
        val item = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)
        val uri = item?.uri
        // Copied images and files are sent as files.
        if (item?.text == null && uri != null) Link.sendFiles(listOf(uri)) else Link.sendClip(item?.text?.toString() ?: "")
        finish()
    }
}

/** "Copy to Mac" in the menu for selected text. */
class CopyTextActivity : Activity() {
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        Link.sendClip(intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString() ?: "")
        finish()
    }
}

/** "Send to Mac" in the Share menu. */
class ShareActivity : Activity() {
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        try {
            val uris = if (intent.action == Intent.ACTION_SEND_MULTIPLE) intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
                else listOfNotNull(intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java))
            if (uris.isNotEmpty()) {
                keepAccess(uris); Link.sendFiles(uris)
            } else Link.sendClip(intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString() ?: "")
        } catch (_: RuntimeException) { Link.say("That can't be shared") }   // malformed data from another app
        finish()
    }

    /** Access to shared files ends with this screen unless it is passed on to the service. */
    private fun keepAccess(uris: List<Uri>) {
        if (!Link.store.isPaired) return
        val ours = uris.filter { it.scheme == "content" }.ifEmpty { return }
        val clip = android.content.ClipData.newRawUri(null, ours[0]).apply { ours.drop(1).forEach { addItem(android.content.ClipData.Item(it)) } }
        try { startForegroundService(Intent(this, LinkService::class.java).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION).apply { clipData = clip }) } catch (_: SecurityException) {}
    }
}

/** The "Clipboard to Mac" button in Quick Settings. */
class ClipboardTile : TileService() {
    override fun onClick() = unlockAndRun {
        startActivityAndCollapse(PendingIntent.getActivity(this, 4, Intent(this, ClipboardActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), PendingIntent.FLAG_IMMUTABLE))
    }
}
