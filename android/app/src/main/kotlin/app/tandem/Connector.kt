package app.tandem

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.RouteInfo
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.ParcelUuid
import app.tandem.core.BluetoothIds
import app.tandem.core.ByteStream
import app.tandem.core.Handshake
import app.tandem.core.HandshakeResult
import app.tandem.core.IoByteStream
import java.io.Closeable
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit

/** Finds the Mac and runs the handshake with it, over Wi-Fi or Bluetooth. All calls block. */
class Connector(private val context: Context) {
    private val timer = ScheduledThreadPoolExecutor(1).apply { removeOnCancelPolicy = true }

    /** Why the last attempt failed, in words for the main screen. Empty after a success. */
    @Volatile var wifiNote = ""; private set
    @Volatile var bluetoothNote = ""; private set

    fun has(permission: String) = context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    /** The handshake has no timeouts of its own, so this closes the stream when time runs out. */
    private fun handshake(stream: ByteStream, mode: Byte, key: ByteArray, seconds: Long): HandshakeResult {
        val stop = timer.schedule({ stream.close() }, seconds, TimeUnit.SECONDS)
        try { return Handshake.initiate(stream, mode, key) } catch (e: Exception) { stream.close(); throw e } finally { stop.cancel(false) }
    }

    // Wi-Fi

    private fun wifiNetwork(): Network? {
        val cm = context.getSystemService(ConnectivityManager::class.java)
        @Suppress("DEPRECATION")
        return cm.allNetworks.firstOrNull { cm.getNetworkCapabilities(it)?.run {
            hasTransport(NetworkCapabilities.TRANSPORT_WIFI) && !hasTransport(NetworkCapabilities.TRANSPORT_VPN) } == true }
    }

    /** Never connects to an address on the internet. */
    private fun isLocal(a: InetAddress) = a.isSiteLocalAddress || a.isLinkLocalAddress || (a.address.size == 16 && a.address[0].toInt() and 0xfe == 0xfc)

    /** True only for an address on a network this phone provides, so nothing is ever tried over mobile data or a VPN. */
    private fun onOwnHotspot(a: InetAddress): Boolean {
        val cm = context.getSystemService(ConnectivityManager::class.java)
        @Suppress("DEPRECATION") val joined = cm.allNetworks.mapNotNull { cm.getLinkProperties(it)?.interfaceName }
        return NetworkInterface.getNetworkInterfaces().asSequence().filter { it.isUp && !it.isLoopback && !it.isPointToPoint && it.name !in joined }
            .flatMap { it.interfaceAddresses }.any { i ->
                val bits = i.networkPrefixLength.toInt()
                i.address.address.size == a.address.size && bits > 0 && (0 until bits).all { b ->
                    (i.address.address[b / 8].toInt() xor a.address[b / 8].toInt()) and (0x80 shr b % 8) == 0
                }
            }
    }

    private fun hasVpn(): Boolean {
        val cm = context.getSystemService(ConnectivityManager::class.java)
        @Suppress("DEPRECATION") return cm.allNetworks.any { cm.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true }
    }

    /** True if an ordinary connection to [a] would leave by Wi-Fi, and not by mobile data or through a VPN's tunnel. */
    private fun ordinaryRouteIsWifi(a: InetAddress): Boolean {
        val cm = context.getSystemService(ConnectivityManager::class.java)
        val active = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(active) ?: return false
        if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
        // Some VPNs, such as ad blockers, only take over part of the traffic and leave local addresses alone.
        if (wifiNetwork()?.let { cm.getNetworkCapabilities(it) }?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) != true) return false
        val route = cm.getLinkProperties(active)?.routes?.filter { it.matches(a) }?.maxByOrNull { it.destination.prefixLength }
        return route == null || route.type != RouteInfo.RTN_UNICAST
    }

    private fun reason(e: Throwable): String {
        val root = generateSequence(e) { it.cause }.last()
        return if (e is java.net.SocketTimeoutException) "no answer" else (root.message ?: root.javaClass.simpleName).take(90)
    }

    /** Problems from the current search, one per way of connecting. */
    private val problems = LinkedHashSet<String>()

    private fun tryAddress(address: InetAddress, port: Int, mode: Byte, key: ByteArray, answered: () -> Unit): HandshakeResult? {
        if (!isLocal(address)) return null
        val wifi = wifiNetwork()
        // First uses Wi-Fi directly, which also works with VPNs that allow it. Without Wi-Fi, the Mac may be on this phone's own hotspot.
        val ways = listOfNotNull<Pair<String, () -> Socket>>(
            wifi?.let { "direct" to { it.socketFactory.createSocket() } },
            if (if (wifi == null) onOwnHotspot(address) else ordinaryRouteIsWifi(address)) "ordinary" to { Socket() } else null)
        for ((name, make) in ways) {
            var socket: Socket? = null; var connected = false
            try {
                socket = make()
                socket.tcpNoDelay = true
                socket.connect(InetSocketAddress(address, port), 4000)
                connected = true; answered()
                return handshake(IoByteStream(socket.getInputStream(), socket.getOutputStream(), socket), mode, key, 6)
            } catch (e: Exception) {
                try { socket?.close() } catch (_: IOException) {}
                synchronized(problems) { if (problems.size < 6) problems += "${address.hostAddress} $name: ${reason(e)}" }
                if (connected) return null   // the network is fine, so another way would not help
            }
        }
        return null
    }

    /** Tries [known] addresses first, then whatever Bonjour finds. Returns the address that worked. */
    fun wifi(mode: Byte, key: ByteArray, known: List<Pair<String, Int>>): Pair<HandshakeResult, Pair<String, Int>>? {
        if (!has(Manifest.permission.ACCESS_LOCAL_NETWORK) && android.os.Build.VERSION.SDK_INT >= 37) { wifiNote = "Tandem is not allowed to use nearby devices."; return null }
        var seen = false; var answered = false
        synchronized(problems) { problems.clear() }
        return findOnWifi(mode, key, known, { seen = true }, { answered = true }).also {
            wifiNote = when {
                it != null -> ""
                answered -> "Your Mac answered but did not accept the connection."
                wifiNetwork() == null -> "This phone is not on Wi-Fi."
                hasVpn() -> "A VPN or ad blocker is on, and may be stopping Tandem. In that app, let Tandem bypass it, or turn it off to test."
                seen || problems.isNotEmpty() -> "Your Mac is on this Wi-Fi but the connection failed."
                else -> "Your Mac was not found on this Wi-Fi."
            } + if (it != null) "" else synchronized(problems) { if (problems.isEmpty()) "" else problems.joinToString("; ", " (", ")") }
        }
    }

    private fun findOnWifi(mode: Byte, key: ByteArray, known: List<Pair<String, Int>>, seen: () -> Unit, answered: () -> Unit): Pair<HandshakeResult, Pair<String, Int>>? {
        for ((host, port) in known) {
            val a = try { InetAddress.getByName(host) } catch (_: Exception) { continue }   // always a literal address
            tryAddress(a, port, mode, key, answered)?.let { return it to (host to port) }
        }
        val found = LinkedBlockingQueue<NsdServiceInfo>()
        return discover(found).use {
            val end = System.nanoTime() + 6_000_000_000
            val tried = HashSet<Pair<InetAddress, Int>>()
            while (tried.size < 12) {
                val info = found.poll(end - System.nanoTime(), TimeUnit.NANOSECONDS) ?: break
                if (info.hostAddresses.isNotEmpty()) seen()
                for (a in info.hostAddresses.sortedBy { it.address.size }) {
                    if (!tried.add(a to info.port)) continue
                    tryAddress(a, info.port, mode, key, answered)?.let { r -> return@use r to (a.hostAddress!! to info.port) }
                }
            }
            null
        }
    }

    private fun discover(found: LinkedBlockingQueue<NsdServiceInfo>): Closeable {
        val nsd = context.getSystemService(NsdManager::class.java)
        val now = Runnable::run
        val lookups = java.util.Collections.synchronizedList(mutableListOf<NsdManager.ServiceInfoCallback>())
        val listener = object : NsdManager.DiscoveryListener {
            override fun onServiceFound(s: NsdServiceInfo) {
                if (lookups.size >= 8) return
                val cb = object : NsdManager.ServiceInfoCallback {
                    override fun onServiceUpdated(info: NsdServiceInfo) { found += info }
                    override fun onServiceInfoCallbackRegistrationFailed(e: Int) {}
                    override fun onServiceLost() {}
                    override fun onServiceInfoCallbackUnregistered() {}
                }
                lookups += cb
                try { nsd.registerServiceInfoCallback(s, now, cb) } catch (_: Exception) { lookups -= cb }
            }
            override fun onServiceLost(s: NsdServiceInfo) {}
            override fun onDiscoveryStarted(t: String) {}
            override fun onDiscoveryStopped(t: String) {}
            override fun onStartDiscoveryFailed(t: String, e: Int) {}
            override fun onStopDiscoveryFailed(t: String, e: Int) {}
        }
        try { nsd.discoverServices("_tandem._tcp", NsdManager.PROTOCOL_DNS_SD, wifiNetwork(), now, listener) } catch (_: Exception) {}
        return Closeable {
            try { nsd.stopServiceDiscovery(listener) } catch (_: Exception) {}
            lookups.toList().forEach { try { nsd.unregisterServiceInfoCallback(it) } catch (_: Exception) {} }
        }
    }

    // Bluetooth

    val canUseBluetooth get() = has(Manifest.permission.BLUETOOTH_SCAN) && has(Manifest.permission.BLUETOOTH_CONNECT) &&
        context.getSystemService(BluetoothManager::class.java)?.adapter?.isEnabled == true

    @SuppressLint("MissingPermission")
    fun bluetooth(mode: Byte, key: ByteArray): HandshakeResult? {
        if (!canUseBluetooth) { bluetoothNote = "Bluetooth is off or not allowed for Tandem."; return null }
        var found = false
        val scanner = context.getSystemService(BluetoothManager::class.java).adapter.bluetoothLeScanner ?: return null
        val today = BluetoothIds.day()
        val days = listOf(today, today - 1, today + 1)   // the two clocks may disagree around midnight
        val hit = CompletableFuture<Pair<BluetoothDevice, Int>>()
        val callback = object : ScanCallback() {
            override fun onScanResult(type: Int, r: ScanResult) {
                val ids = r.scanRecord?.serviceUuids?.map { it.uuid } ?: return
                days.firstOrNull { BluetoothIds.service(key, it) in ids }?.let { hit.complete(r.device to it) }
            }
            override fun onScanFailed(e: Int) { hit.completeExceptionally(IOException("scan $e")) }
        }
        try {
            scanner.startScan(days.map { ScanFilter.Builder().setServiceUuid(ParcelUuid(BluetoothIds.service(key, it))).build() },
                ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(), callback)
            val (device, day) = try { hit.get(12, TimeUnit.SECONDS) } finally { try { scanner.stopScan(callback) } catch (_: Exception) {} }
            found = true
            return open(device, BluetoothIds.service(key, day), BluetoothIds.port(key, day), mode, key).also { bluetoothNote = "" }
        } catch (e: Exception) {
            val why = (e as? java.util.concurrent.ExecutionException)?.cause ?: e
            bluetoothNote = if (found) "Your Mac is nearby but the connection failed (${why.message ?: why.javaClass.simpleName})."
                else if (why is java.util.concurrent.TimeoutException) "Your Mac was not found nearby." else "Searching failed (${why.message ?: why.javaClass.simpleName})."
            return null
        }
    }

    /** Android has no public call for this. If it is ever removed, connecting still works whenever nothing is remembered. */
    private fun forgetServices(g: BluetoothGatt) { try { BluetoothGatt::class.java.getMethod("refresh").invoke(g) } catch (_: Exception) {} }

    @SuppressLint("MissingPermission")
    private fun open(device: BluetoothDevice, service: UUID, port: UUID, mode: Byte, key: ByteArray): HandshakeResult {
        val psm = CompletableFuture<Int>()
        val gatt = device.connectGatt(context, false, object : BluetoothGattCallback() {
            override fun onConnectionStateChange(g: BluetoothGatt, status: Int, state: Int) {
                if (state == BluetoothProfile.STATE_CONNECTED) {
                    // Android may remember the services from an earlier day, when their identifiers were different.
                    forgetServices(g)
                    timer.schedule({ try { g.discoverServices() } catch (_: Exception) {} }, 400, TimeUnit.MILLISECONDS)
                }
                else if (state == BluetoothProfile.STATE_DISCONNECTED) psm.completeExceptionally(IOException("disconnected"))
            }
            override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
                val c = g.getService(service)?.getCharacteristic(port)
                if (c == null || !g.readCharacteristic(c)) psm.completeExceptionally(IOException("no channel"))
            }
            override fun onCharacteristicRead(g: BluetoothGatt, c: BluetoothGattCharacteristic, v: ByteArray, status: Int) {
                if (status == BluetoothGatt.GATT_SUCCESS && v.size == 2) psm.complete((v[0].toInt() and 0xff shl 8) or (v[1].toInt() and 0xff))
                else psm.completeExceptionally(IOException("no channel"))
            }
        }, BluetoothDevice.TRANSPORT_LE) ?: throw IOException("no connection")
        try {
            // "Insecure" only means without Bluetooth's own pairing. The Tandem handshake authenticates and encrypts.
            val socket = device.createInsecureL2capChannel(psm.get(12, TimeUnit.SECONDS))
            val closer = Closeable { try { socket.close() } catch (_: IOException) {}; gatt.disconnect(); gatt.close() }
            val stop = timer.schedule({ closer.close() }, 12, TimeUnit.SECONDS)
            try { socket.connect() } finally { stop.cancel(false) }
            return handshake(IoByteStream(socket.inputStream, socket.outputStream, closer), mode, key, 18)
        } catch (e: Exception) { gatt.disconnect(); gatt.close(); throw e }
    }
}
