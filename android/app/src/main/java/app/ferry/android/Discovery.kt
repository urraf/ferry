package app.ferry.android

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.SystemClock
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.ArrayDeque
import java.util.concurrent.Executors

data class Peer(
    val id: String,
    val name: String,
    val platform: String,
    val host: String,
    val port: Int,
    val manual: Boolean = false,
) {
    val isComputer get() = platform == "mac" || platform == "cli" || platform == "windows" || platform == "linux"
}

private const val TAG = "FerryDiscovery"

/**
 * Bonjour/NSD + UDP beacon discovery (PROTOCOL.md "Discovery"). Reference-counted: the receive
 * service and any visible screen acquire it. Advertising happens only while we have a listening port.
 */
object Discovery {
    private class Entry(
        val id: String,
        var name: String,
        var platform: String,
        var host: String,
        var port: Int,
        var nsdAlive: Boolean = false,
        var lastBeacon: Long = 0L,
        var serviceName: String? = null,
    )

    private lateinit var app: Context
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val entries = LinkedHashMap<String, Entry>()
    private val _found = MutableStateFlow<List<Peer>>(emptyList())
    private val _peers = MutableStateFlow<List<Peer>>(emptyList())
    /** Discovered peers + manually added ones, sorted by name. */
    val peers: StateFlow<List<Peer>> = _peers

    private val users = mutableSetOf<String>()
    private var running = false
    private var advertisePort: Int? = null

    private var nsd: NsdManager? = null
    private var regListener: NsdManager.RegistrationListener? = null
    private var discListener: NsdManager.DiscoveryListener? = null
    private val infoCallbacks = HashMap<String, Any>() // serviceName -> ServiceInfoCallback (API 34+)
    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private val executor = Executors.newSingleThreadExecutor()

    private var udp: DatagramSocket? = null
    /** Send-only sockets bound to each LAN interface address (so 255.255.255.255 leaves hotspot interfaces too). */
    private val ifaceSockets = HashMap<String, DatagramSocket>()
    private var ifaceSig = ""

    private val _scanning = MutableStateFlow(false)
    /** True for ~5 s after a refresh (UI shows "Scanning…"). */
    val scanning: StateFlow<Boolean> = _scanning
    private var scanJob: Job? = null

    private val _localAddrs = MutableStateFlow<List<LocalAddr>>(emptyList())
    /** This phone's LAN addresses (Wi-Fi, hotspot, tethering) for "This phone: …". */
    val localAddrs: StateFlow<List<LocalAddr>> = _localAddrs
    private val _netStatus = MutableStateFlow(NetStatus(usable = true, mobileData = false, addrs = emptyList()))
    /**
     * PROTOCOL.md "Network-state guidance": live "is there a usable local network" state. Updated every
     * 1.5 s while a screen is visible (5 s otherwise) and on every ConnectivityManager change.
     */
    val netStatus: StateFlow<NetStatus> = _netStatus
    private val netLock = Any()
    private var jobs = mutableListOf<Job>()
    private var multicastLock: WifiManager.MulticastLock? = null
    private var netCallback: ConnectivityManager.NetworkCallback? = null

    fun init(ctx: Context) {
        app = ctx.applicationContext
        nsd = app.getSystemService(NsdManager::class.java)
        combine(_found, Prefs.manual) { found, manual ->
            val foundHosts = found.map { it.host }.toSet()
            val manualPeers = manual.mapNotNull { hp ->
                val (h, p) = parseHostPort(hp) ?: return@mapNotNull null
                if (h in foundHosts) null else Peer("manual:$hp", h, "unknown", h, p, manual = true)
            }
            found + manualPeers
        }.onEach { _peers.value = it }.launchIn(scope)
        scope.launch { checkNet() }
    }

    fun parseHostPort(s: String): Pair<String, Int>? {
        val t = s.trim()
        if (t.isEmpty()) return null
        val idx = t.lastIndexOf(':')
        return if (idx > 0 && t.count { it == ':' } == 1) {
            val p = t.substring(idx + 1).toIntOrNull() ?: return null
            if (p !in 1..65535) return null
            t.substring(0, idx) to p
        } else t to Proto.TCP_PORT
    }

    /** Current address of a peer by id (for auto-reconnect after its IP changed). */
    fun find(id: String): Peer? = _peers.value.firstOrNull { it.id == id }

    /**
     * PROTOCOL.md "Discovery refresh": drop beacon-only peers, send 3 announces 300 ms apart,
     * restart the NSD browse, show "Scanning…" for ~5 s.
     */
    fun refresh() {
        synchronized(this) {
            if (!running) return
            synchronized(entries) {
                val it = entries.values.iterator()
                while (it.hasNext()) if (!it.next().nsdAlive) it.remove()
            }
            publish()
            stopNsdDiscovery(); startNsdDiscovery()
        }
        Log.i(TAG, "refresh")
        scanJob?.cancel()
        _scanning.value = true
        scanJob = scope.launch {
            repeat(3) { sendAnnounce(); delay(300) }
            delay(4100)
            _scanning.value = false
        }
    }

    @Synchronized
    fun acquire(tag: String) {
        users += tag
        if (!running) start()
    }

    @Synchronized
    fun release(tag: String) {
        users -= tag
        if (users.isEmpty() && running) stop()
    }

    @Synchronized
    fun setAdvertising(port: Int?) {
        if (advertisePort == port) return
        advertisePort = port
        if (running) {
            unregisterService()
            if (port != null) {
                registerService(port)
                scope.launch { sendAnnounce() }
            }
        }
    }

    /** Re-register with the new name (after a rename). */
    @Synchronized
    fun refreshAdvertisement() {
        val p = advertisePort ?: return
        if (!running) return
        unregisterService()
        registerService(p)
    }

    // ---------------------------------------------------------------- lifecycle

    private fun start() {
        running = true
        Log.i(TAG, "start")
        runCatching {
            val wm = app.getSystemService(WifiManager::class.java)
            multicastLock = wm.createMulticastLock("ferry-discovery").apply {
                setReferenceCounted(false); acquire()
            }
        }
        startUdp()
        startNsdDiscovery()
        advertisePort?.let { registerService(it) }
        jobs += scope.launch { expireLoop() }
        jobs += scope.launch { netLoop() }
        registerNetworkCallback()
    }

    private fun stop() {
        running = false
        Log.i(TAG, "stop")
        jobs.forEach { it.cancel() }
        jobs.clear()
        runCatching { udp?.close() }
        udp = null
        synchronized(ifaceSockets) { ifaceSockets.values.forEach { runCatching { it.close() } }; ifaceSockets.clear() }
        ifaceSig = ""
        stopNsdDiscovery()
        unregisterService()
        runCatching { multicastLock?.release() }
        multicastLock = null
        listOfNotNull(netCallback, anyNetCallback).forEach { cb ->
            runCatching { app.getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(cb) }
        }
        netCallback = null
        anyNetCallback = null
        synchronized(entries) { entries.clear() }
        publish()
    }

    private fun registerNetworkCallback() {
        val cm = app.getSystemService(ConnectivityManager::class.java)
        var first = true
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (first) { first = false; return }
                networkChanged("network available")
            }
            override fun onLost(network: Network) { networkChanged("network lost") }
        }
        // Not restricted to validated/internet networks: a no-internet Wi-Fi is still a LAN for us.
        val req = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .build()
        runCatching { cm.registerNetworkCallback(req, cb); netCallback = cb }

        // Any network (Wi-Fi, cellular, VPN, Ethernet…): keeps netStatus live (card shows/hides at once).
        val any = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) { scope.launch { checkNet() } }
            override fun onLost(network: Network) { scope.launch { checkNet() } }
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) { scope.launch { checkNet() } }
            override fun onLinkPropertiesChanged(network: Network, lp: android.net.LinkProperties) { scope.launch { checkNet() } }
        }
        val anyReq = NetworkRequest.Builder()
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_TRUSTED)
            .build()
        runCatching { cm.registerNetworkCallback(anyReq, any); anyNetCallback = any }
    }

    private var anyNetCallback: ConnectivityManager.NetworkCallback? = null

    /** Recompute [netStatus]; re-announce when interfaces change, refresh as soon as a usable network appears. */
    private fun checkNet() {
        val (prev, st, sig) = synchronized(netLock) {
            val prev = _netStatus.value
            val st = Net.status(app)
            _netStatus.value = st
            if (_localAddrs.value != st.addrs) _localAddrs.value = st.addrs
            Triple(prev, st, Net.signature())
        }
        if (!running) return
        if (prev.usable != st.usable || prev.mobileData != st.mobileData) {
            Log.i(TAG, "network usable=${st.usable} mobileData=${st.mobileData} addrs=${st.addrs.joinToString { it.ip }}")
        }
        if (prev.usable && !st.usable) {
            // Off the LAN: every discovered peer is unreachable now (NSD would only report them lost much later).
            synchronized(entries) { entries.clear() }
            publish()
        }
        if (sig != ifaceSig) {
            ifaceSig = sig
            if (!prev.usable && st.usable) refresh() // Wi-Fi joined / hotspot started: scan + announce now
            networkChanged("interfaces changed [$sig]")
        }
    }

    private var changeJob: Job? = null

    /** Wi-Fi switched, or tethering started/stopped: re-acquire the multicast lock, restart NSD, re-announce. */
    private fun networkChanged(why: String) {
        changeJob?.cancel()
        changeJob = scope.launch {
            delay(1500) // let addresses settle
            synchronized(this@Discovery) {
                if (!running) return@launch
                Log.i(TAG, "$why; re-announcing on ${Net.lanInterfaces().joinToString { "${it.name}=${it.addr}" }}")
                runCatching { multicastLock?.release() }
                runCatching {
                    multicastLock = app.getSystemService(WifiManager::class.java).createMulticastLock("ferry-discovery").apply {
                        setReferenceCounted(false); acquire()
                    }
                }
                synchronized(ifaceSockets) { ifaceSockets.values.forEach { runCatching { it.close() } }; ifaceSockets.clear() }
                stopNsdDiscovery(); startNsdDiscovery()
                advertisePort?.let { unregisterService(); registerService(it) }
            }
            synchronized(netLock) { ifaceSig = Net.signature() }
            checkNet()
            repeat(3) { sendAnnounce(); delay(300) }
        }
    }

    /**
     * No NetworkCallback fires for our own hotspot (soft-AP) side: poll the interfaces, every 1.5 s while
     * a screen is visible (the no-network card must vanish as soon as the hotspot starts), else every 5 s.
     */
    private suspend fun netLoop() {
        ifaceSig = Net.signature()
        while (scope.isActive) {
            checkNet()
            val visible = synchronized(this) { users.any { it == "main" || it == "share" } }
            delay(if (visible) 1500 else 5000)
        }
    }

    // ---------------------------------------------------------------- peers

    private fun publish() {
        val list = synchronized(entries) {
            entries.values.map { Peer(it.id, it.name, it.platform, it.host, it.port) }
        }.sortedBy { it.name.lowercase() }
        _found.value = list
    }

    private fun upsert(id: String, name: String, platform: String, host: String, port: Int, viaNsd: Boolean, serviceName: String? = null) {
        if (id.isBlank() || id == Prefs.deviceId) return
        var changed: Boolean
        synchronized(entries) {
            val e = entries[id]
            if (e == null) {
                entries[id] = Entry(id, name, platform, host, port).also {
                    if (viaNsd) { it.nsdAlive = true; it.serviceName = serviceName } else it.lastBeacon = SystemClock.elapsedRealtime()
                }
                changed = true
                Log.i(TAG, "found $name ($platform) $host:$port via ${if (viaNsd) "nsd" else "beacon"}")
            } else {
                changed = e.name != name || e.platform != platform || e.host != host || e.port != port
                e.name = name; e.platform = platform
                // most recently confirmed address wins
                e.host = host; e.port = port
                if (viaNsd) { e.nsdAlive = true; if (serviceName != null) e.serviceName = serviceName }
                else e.lastBeacon = SystemClock.elapsedRealtime()
            }
        }
        if (changed) publish()
    }

    private suspend fun expireLoop() {
        while (scope.isActive) {
            delay(1000)
            val now = SystemClock.elapsedRealtime()
            var removed = false
            synchronized(entries) {
                val it = entries.values.iterator()
                while (it.hasNext()) {
                    val e = it.next()
                    if (!e.nsdAlive && now - e.lastBeacon > 8000) { it.remove(); removed = true }
                }
            }
            if (removed) publish()
        }
    }

    // ---------------------------------------------------------------- UDP beacons

    private fun beaconJson(type: String, port: Int) = JSONObject().apply {
        put("app", "ferry"); put("v", 1); put("type", type)
        put("id", Prefs.deviceId); put("name", Prefs.name.value)
        put("platform", "android"); put("port", port)
    }.toString().toByteArray(Charsets.UTF_8)

    private fun startUdp() {
        val s = runCatching {
            DatagramSocket(null).apply {
                reuseAddress = true
                broadcast = true
                bind(InetSocketAddress(Proto.UDP_PORT))
            }
        }.onFailure { Log.w(TAG, "UDP bind failed", it) }.getOrNull() ?: return
        udp = s
        jobs += scope.launch { udpReceiveLoop(s) }
        jobs += scope.launch {
            while (isActive) {
                sendAnnounce()
                delay(2000)
            }
        }
    }

    private fun sendAnnounce() {
        val port = advertisePort ?: return
        val s = udp ?: return
        val data = beaconJson("announce", port)
        val bcast = InetAddress.getByName("255.255.255.255")
        val ifaces = Net.lanInterfaces()
        var sent = 0
        // 1) from the 0.0.0.0:47001 socket: limited broadcast (default route) + every directed broadcast (subnet routes)
        if (runCatching { s.send(DatagramPacket(data, data.size, bcast, Proto.UDP_PORT)) }.isSuccess) sent++
        for (i in ifaces) {
            val b = i.broadcast ?: continue
            if (runCatching { s.send(DatagramPacket(data, data.size, InetAddress.getByName(b), Proto.UDP_PORT)) }.isSuccess) sent++
        }
        // 2) from a socket bound to each interface address: with no default route (phone is the hotspot,
        //    mobile data off) Linux sends a limited broadcast out of the interface owning the source address.
        for (i in ifaces) {
            val sock = synchronized(ifaceSockets) {
                ifaceSockets.getOrPut(i.addr) {
                    runCatching {
                        DatagramSocket(null).apply { reuseAddress = true; broadcast = true; bind(InetSocketAddress(InetAddress.getByName(i.addr), 0)) }
                    }.getOrNull() ?: return@synchronized null
                }
            } ?: continue
            if (runCatching { sock.send(DatagramPacket(data, data.size, bcast, Proto.UDP_PORT)) }.isSuccess) sent++
        }
        if (sent == 0) Log.w(TAG, "announce: nothing sent")
    }

    private fun udpReceiveLoop(s: DatagramSocket) {
        val buf = ByteArray(4096)
        while (!s.isClosed) {
            val pkt = DatagramPacket(buf, buf.size)
            try {
                s.receive(pkt)
            } catch (e: Exception) {
                if (s.isClosed) return
                Thread.sleep(100) // never spin on a persistent socket error
                continue
            }
            val src = pkt.address as? Inet4Address ?: continue
            val o = runCatching { JSONObject(String(pkt.data, pkt.offset, pkt.length, Charsets.UTF_8)) }.getOrNull() ?: continue
            if (o.optString("app") != "ferry") continue
            val id = o.optString("id")
            if (id.isBlank() || id == Prefs.deviceId) continue
            val type = o.optString("type")
            if (type != "announce" && type != "reply") continue
            val port = o.optInt("port", 0)
            if (port !in 1..65535) continue
            upsert(id, o.optString("name", "Unknown").take(100), o.optString("platform", "").take(20), src.hostAddress ?: continue, port, viaNsd = false)
            if (type == "announce") {
                val myPort = advertisePort ?: continue
                val reply = beaconJson("reply", myPort)
                runCatching { s.send(DatagramPacket(reply, reply.size, src, Proto.UDP_PORT)) }
            }
        }
    }

    // ---------------------------------------------------------------- NSD

    private fun registerService(port: Int) {
        val mgr = nsd ?: return
        val info = NsdServiceInfo().apply {
            serviceName = Prefs.name.value.take(63)
            serviceType = Proto.SERVICE_TYPE
            setPort(port)
            setAttribute("id", Prefs.deviceId)
            setAttribute("name", Prefs.name.value)
            setAttribute("platform", "android")
            setAttribute("v", "1")
        }
        val l = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(si: NsdServiceInfo) { Log.i(TAG, "registered ${si.serviceName} :$port") }
            override fun onRegistrationFailed(si: NsdServiceInfo, err: Int) { Log.w(TAG, "register failed $err") }
            override fun onServiceUnregistered(si: NsdServiceInfo) {}
            override fun onUnregistrationFailed(si: NsdServiceInfo, err: Int) {}
        }
        runCatching { mgr.registerService(info, NsdManager.PROTOCOL_DNS_SD, l); regListener = l }
            .onFailure { Log.w(TAG, "registerService", it) }
    }

    private fun unregisterService() {
        val l = regListener ?: return
        regListener = null
        runCatching { nsd?.unregisterService(l) }
    }

    private fun startNsdDiscovery() {
        val mgr = nsd ?: return
        val l = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) {}
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) { Log.w(TAG, "discovery failed $errorCode") }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onServiceFound(si: NsdServiceInfo) {
                if (Build.VERSION.SDK_INT >= 34) watchService(si) else enqueueResolve(si)
            }
            override fun onServiceLost(si: NsdServiceInfo) { serviceLost(si.serviceName) }
        }
        runCatching { mgr.discoverServices(Proto.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, l); discListener = l }
            .onFailure { Log.w(TAG, "discoverServices", it) }
    }

    private fun stopNsdDiscovery() {
        discListener?.let { l -> runCatching { nsd?.stopServiceDiscovery(l) } }
        discListener = null
        if (Build.VERSION.SDK_INT >= 34) {
            synchronized(infoCallbacks) {
                infoCallbacks.values.forEach { cb ->
                    runCatching { nsd?.unregisterServiceInfoCallback(cb as NsdManager.ServiceInfoCallback) }
                }
                infoCallbacks.clear()
            }
        }
        synchronized(resolveQueue) { resolveQueue.clear(); resolving = false }
    }

    private fun serviceLost(serviceName: String) {
        if (Build.VERSION.SDK_INT >= 34) {
            val cb = synchronized(infoCallbacks) { infoCallbacks.remove(serviceName) }
            if (cb != null) runCatching { nsd?.unregisterServiceInfoCallback(cb as NsdManager.ServiceInfoCallback) }
        }
        var changed = false
        synchronized(entries) {
            val it = entries.values.iterator()
            while (it.hasNext()) {
                val e = it.next()
                if (e.serviceName == serviceName) {
                    e.nsdAlive = false
                    if (SystemClock.elapsedRealtime() - e.lastBeacon > 8000) { it.remove(); changed = true }
                }
            }
        }
        if (changed) publish()
    }

    private fun handleResolved(si: NsdServiceInfo, addrs: List<InetAddress>) {
        val attrs = si.attributes ?: emptyMap()
        fun attr(k: String) = attrs[k]?.let { String(it, Charsets.UTF_8) }
        val id = attr("id") ?: return
        if (id == Prefs.deviceId) return
        val addr = addrs.firstOrNull { it is Inet4Address } ?: addrs.firstOrNull() ?: return
        var host = addr.hostAddress ?: return
        host = host.substringBefore('%').let { if (addr is Inet4Address) it else host }
        upsert(id, attr("name") ?: si.serviceName, attr("platform") ?: "", host, si.port, viaNsd = true, serviceName = si.serviceName)
    }

    @android.annotation.TargetApi(34)
    private fun watchService(si: NsdServiceInfo) {
        val mgr = nsd ?: return
        val key = si.serviceName
        synchronized(infoCallbacks) { if (infoCallbacks.containsKey(key)) return }
        val cb = object : NsdManager.ServiceInfoCallback {
            override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) { Log.w(TAG, "info cb failed $errorCode") }
            override fun onServiceUpdated(info: NsdServiceInfo) { handleResolved(info, info.hostAddresses) }
            override fun onServiceLost() {}
            override fun onServiceInfoCallbackUnregistered() {}
        }
        synchronized(infoCallbacks) { infoCallbacks[key] = cb }
        runCatching { mgr.registerServiceInfoCallback(si, executor, cb) }
            .onFailure { synchronized(infoCallbacks) { infoCallbacks.remove(key) } }
    }

    private fun enqueueResolve(si: NsdServiceInfo) {
        synchronized(resolveQueue) {
            resolveQueue.add(si)
            if (resolving) return
            resolving = true
        }
        resolveNext()
    }

    @Suppress("DEPRECATION")
    private fun resolveNext() {
        val next = synchronized(resolveQueue) {
            val n = resolveQueue.poll()
            if (n == null) resolving = false
            n
        } ?: return
        val mgr = nsd ?: return
        runCatching {
            mgr.resolveService(next, object : NsdManager.ResolveListener {
                override fun onResolveFailed(si: NsdServiceInfo, errorCode: Int) { resolveNext() }
                override fun onServiceResolved(si: NsdServiceInfo) {
                    si.host?.let { handleResolved(si, listOf(it)) }
                    resolveNext()
                }
            })
        }.onFailure { resolveNext() }
    }
}
