package app.tandem.vpntest

import android.app.Activity
import android.content.Intent
import android.net.VpnService
import android.os.Bundle
import android.os.ParcelFileDescriptor

/** mode: "all" takes every connection and drops it, "part" takes only one unrelated range, "off" stops. */
class Go : Activity() {
    override fun onCreate(b: Bundle?) {
        super.onCreate(b); VpnService.prepare(this)
        startService(Intent(this, Vpn::class.java).putExtra("mode", intent.getStringExtra("mode"))); finish()
    }
}

class Vpn : VpnService() {
    private var tunnel: ParcelFileDescriptor? = null
    override fun onStartCommand(i: Intent?, f: Int, id: Int): Int {
        tunnel?.close(); tunnel = null
        when (i?.getStringExtra("mode")) {
            "all" -> tunnel = Builder().addAddress("10.99.0.2", 32).addRoute("0.0.0.0", 0).establish()
            "part" -> tunnel = Builder().addAddress("10.99.0.2", 32).addRoute("10.99.0.0", 24).establish()
            else -> stopSelf()
        }
        return START_NOT_STICKY
    }
}
