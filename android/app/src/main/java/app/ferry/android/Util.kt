package app.ferry.android

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.util.Locale

object Fmt {
    fun bytes(b: Long): String {
        if (b < 1000) return "$b B"
        val units = arrayOf("KB", "MB", "GB", "TB")
        var v = b.toDouble()
        var i = -1
        while (v >= 1000 && i < units.size - 1) { v /= 1000; i++ }
        return if (v >= 100) String.format(Locale.US, "%.0f %s", v, units[i])
        else String.format(Locale.US, "%.1f %s", v, units[i])
    }

    fun speed(bytesPerSec: Double): String =
        String.format(Locale.US, "%.1f MB/s", bytesPerSec / 1_000_000.0)

    fun count(n: Int, one: String, many: String = one + "s") = "$n ${if (n == 1) one else many}"
}

/** A LAN address of this phone, labelled for the UI ("Hotspot: 10.42.0.1"). */
data class LocalAddr(val label: String, val ip: String, val kind: NetLogic.Kind)

/**
 * PROTOCOL.md "Network-state guidance". [usable] = some up, non-loopback IPv4 interface that is not
 * cellular/VPN exists (Wi-Fi client, own hotspot, USB/Bluetooth tethering, Ethernet).
 * [mobileData] = a cellular network is up (shown as "Mobile data can't be used for Ferry").
 */
data class NetStatus(val usable: Boolean, val mobileData: Boolean, val addrs: List<LocalAddr>)

object Net {
    /** Interface names the OS reports as cellular or VPN (refreshed by [status]). */
    @Volatile private var excluded: Set<String> = emptySet()

    /** Every up IPv4 interface (including soft-AP / tethering ones, which no NetworkCallback reports). */
    fun interfaces(): List<NetLogic.Iface> {
        val out = mutableListOf<NetLogic.Iface>()
        runCatching {
            for (ni in NetworkInterface.getNetworkInterfaces()) {
                if (!runCatching { ni.isUp && !ni.isLoopback }.getOrDefault(false)) continue
                for (ia in ni.interfaceAddresses) {
                    val a = ia.address as? Inet4Address ?: continue
                    out += NetLogic.Iface(ni.name, a.hostAddress ?: continue, ia.networkPrefixLength.toInt(), ia.broadcast?.hostAddress)
                }
            }
        }
        return out
    }

    fun lanInterfaces() = NetLogic.lanInterfaces(interfaces(), excluded)

    fun localAddrs(): List<LocalAddr> = lanInterfaces().map { LocalAddr(it.kind.label, it.addr, it.kind) }

    /** Best-guess LAN IPv4 of this phone (Wi-Fi first, then hotspot/tethering). */
    fun localIpv4(): String? = lanInterfaces().firstOrNull()?.addr

    fun isHotspot() = NetLogic.isHotspot(interfaces(), excluded)

    /** Stable signature of the LAN interfaces (changes when Wi-Fi/hotspot/tethering come and go). */
    fun signature() = NetLogic.signature(interfaces(), excluded)

    /** Current network state; also refreshes the cellular/VPN interface exclusion list. Call off the main thread. */
    @Suppress("DEPRECATION")
    fun status(ctx: Context): NetStatus {
        val ex = HashSet<String>()
        var mobile = false
        runCatching {
            val cm = ctx.getSystemService(ConnectivityManager::class.java)
            for (n in cm.allNetworks) {
                val caps = cm.getNetworkCapabilities(n) ?: continue
                val cell = caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
                val vpn = caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                if (!cell && !vpn) continue
                if (cell) mobile = true
                cm.getLinkProperties(n)?.interfaceName?.let { ex += it }
            }
        }
        excluded = ex
        val all = interfaces()
        val lan = NetLogic.lanInterfaces(all, ex)
        return NetStatus(lan.isNotEmpty(), mobile, lan.map { LocalAddr(it.kind.label, it.addr, it.kind) })
    }

    /** Directed broadcast addresses of every LAN interface (Wi-Fi, hotspot, tethering). */
    fun broadcastAddresses(): List<InetAddress> =
        lanInterfaces().mapNotNull { it.broadcast }.distinct().mapNotNull { runCatching { InetAddress.getByName(it) }.getOrNull() }

    /** Frequency (MHz) of the Wi-Fi network the phone is connected to as a client, or null. */
    fun wifiFrequency(ctx: Context): Int? {
        runCatching {
            val cm = ctx.getSystemService(ConnectivityManager::class.java)
            for (n in cm.allNetworks) {
                val caps = cm.getNetworkCapabilities(n) ?: continue
                if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) continue
                val f = (caps.transportInfo as? WifiInfo)?.frequency ?: continue
                if (f > 0) return f
            }
        }
        return runCatching {
            @Suppress("DEPRECATION")
            ctx.applicationContext.getSystemService(WifiManager::class.java).connectionInfo?.frequency?.takeIf { it > 0 }
        }.getOrNull()
    }
}
