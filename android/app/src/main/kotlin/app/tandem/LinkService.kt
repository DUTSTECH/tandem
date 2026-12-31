package app.tandem

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.IBinder

/** Keeps the link running while other apps are in use, and shows the lasting notification. */
class LinkService : Service() {
    private val refresh = { getSystemService(NotificationManager::class.java).notify(1, notification()) }
    private val network = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(n: Network) = Link.nudge()
        override fun onLost(n: Network) = Link.wifiLost()
    }
    private val wake = object : BroadcastReceiver() { override fun onReceive(c: Context, i: Intent) = Link.nudge() }
    private var shown = ""

    override fun onBind(i: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel("link", "Connection", NotificationManager.IMPORTANCE_LOW).apply { setShowBadge(false) })
        nm.createNotificationChannel(NotificationChannel("files", "Received files", NotificationManager.IMPORTANCE_DEFAULT))
        startForeground(1, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        Link.listeners += onChange
        getSystemService(ConnectivityManager::class.java).registerNetworkCallback(NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI).removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET).build(), network)
        registerReceiver(wake, IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON); addAction(android.bluetooth.BluetoothAdapter.ACTION_STATE_CHANGED)
        }, RECEIVER_EXPORTED)   // both are system-only broadcasts
        Link.start()
    }

    private val onChange: () -> Unit = { if (text() != shown) refresh() }

    override fun onStartCommand(i: Intent?, flags: Int, id: Int): Int {
        if (!Link.store.isPaired) { stopSelf(); return START_NOT_STICKY }
        Link.start()
        return START_STICKY
    }

    override fun onDestroy() {
        Link.listeners -= onChange
        getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(network)
        unregisterReceiver(wake)
        Link.stop()
        super.onDestroy()
    }

    private fun text() = Link.transfers.firstOrNull { it.state == Transfer.State.MOVING }?.let { "${if (it.outgoing) "Sending" else "Receiving"} ${it.name}" } ?: Link.status

    private fun notification(): Notification {
        shown = text()
        fun open(c: Class<*>, code: Int, flags: Int = Intent.FLAG_ACTIVITY_NEW_TASK, set: Intent.() -> Unit = {}) =
            PendingIntent.getActivity(this, code, Intent(this, c).addFlags(flags).apply(set), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        return Notification.Builder(this, "link").setSmallIcon(R.drawable.ic_link).setContentTitle(Link.store.macName).setContentText(shown)
            .setOngoing(true).setShowWhen(false).setCategory(Notification.CATEGORY_SERVICE).setContentIntent(open(MainActivity::class.java, 1))
            .addAction(Notification.Action.Builder(Icon.createWithResource(this, R.drawable.ic_link), "Send clipboard", open(ClipboardActivity::class.java, 2)).build())
            .addAction(Notification.Action.Builder(Icon.createWithResource(this, R.drawable.ic_link), "Send photos", open(MainActivity::class.java, 4) { action = MainActivity.PICK_PHOTOS }).build())
            .addAction(Notification.Action.Builder(Icon.createWithResource(this, R.drawable.ic_link), "Send files", open(MainActivity::class.java, 3) { action = MainActivity.PICK }).build())
            .setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE).build()
    }

    companion object {
        fun start(c: Context) {
            if (Link.store.isPaired) try { c.startForegroundService(Intent(c, LinkService::class.java)) } catch (_: Exception) {}
        }

        fun notifyReceived(c: Context, t: Transfer) {
            val view = Intent(Intent.ACTION_VIEW).setDataAndType(t.uri, c.contentResolver.getType(t.uri!!)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            c.getSystemService(NotificationManager::class.java).notify(t.id.hashCode() or 0x100, Notification.Builder(c, "files")
                .setSmallIcon(R.drawable.ic_link).setContentTitle("Received ${t.name}").setContentText("Saved in Downloads/Tandem").setAutoCancel(true)
                .setContentIntent(PendingIntent.getActivity(c, t.id.hashCode(), view, PendingIntent.FLAG_IMMUTABLE)).build())
        }
    }
}

class StartReceiver : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) {
        if (i.action == Intent.ACTION_BOOT_COMPLETED || i.action == Intent.ACTION_MY_PACKAGE_REPLACED) LinkService.start(c)
    }
}
