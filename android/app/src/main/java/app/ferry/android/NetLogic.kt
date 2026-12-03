package app.ferry.android

/**
 * Pure (Android-free) interface classification + broadcast math, unit-tested in src/test.
 * Used to find every LAN the phone is on: Wi-Fi client, its own hotspot (soft-AP), USB/Bluetooth tethering.
 */
object NetLogic {
    enum class Kind(val label: String) {
        WIFI("Wi-Fi"), HOTSPOT("Hotspot"), USB("USB tethering"), BLUETOOTH("Bluetooth tethering"),
        ETHERNET("Ethernet"), WIFI_DIRECT("Wi-Fi Direct"), OTHER("Network"),
        /** Never used for discovery: cellular, VPN, loopback, dummy. */
        EXCLUDED("")
    }

    data class Iface(val name: String, val addr: String, val prefix: Int, val kernelBroadcast: String? = null) {
        val kind get() = kind(name)
        /** Directed broadcast, preferring the kernel's value and computing it from the prefix otherwise. */
        val broadcast get() = kernelBroadcast?.takeIf { it != "0.0.0.0" } ?: broadcastOf(addr, prefix)
    }

    fun kind(name: String): Kind {
        val n = name.lowercase()
        return when {
            n == "lo" || n.startsWith("dummy") || n.startsWith("rmnet") || n.startsWith("ccmni") ||
                n.startsWith("v4-") || n.startsWith("clat") || n.startsWith("pdp") || n.startsWith("tun") ||
                n.startsWith("ipsec") || n.startsWith("ppp") || n.startsWith("ifb") || n.startsWith("sit") ||
                n.startsWith("ip6") || n.startsWith("rev_rmnet") || n.startsWith("seth") -> Kind.EXCLUDED
            n.startsWith("ap") || n.startsWith("swlan") || n.startsWith("softap") || n.startsWith("wifi_ap") -> Kind.HOTSPOT
            // wlan0 is the Wi-Fi client; wlan1/wlan2 are the soft-AP on most devices (Pixel, Xiaomi, Samsung)
            n.startsWith("wlan") -> if (n == "wlan0") Kind.WIFI else Kind.HOTSPOT
            n.startsWith("rndis") || n.startsWith("usb") || n.startsWith("ncm") -> Kind.USB
            n.startsWith("bt-pan") || n.startsWith("bnep") -> Kind.BLUETOOTH
            n.startsWith("eth") -> Kind.ETHERNET
            n.startsWith("p2p") -> Kind.WIFI_DIRECT
            else -> Kind.OTHER
        }
    }

    fun parseIpv4(s: String): Int? {
        val p = s.split('.')
        if (p.size != 4) return null
        var v = 0
        for (x in p) {
            val n = x.toIntOrNull() ?: return null
            if (n !in 0..255) return null
            v = (v shl 8) or n
        }
        return v
    }

    fun formatIpv4(v: Int) = "${(v ushr 24) and 255}.${(v ushr 16) and 255}.${(v ushr 8) and 255}.${v and 255}"

    /** 192.168.43.17/24 -> 192.168.43.255. null for /31, /32 (point-to-point: no broadcast) or bad input. */
    fun broadcastOf(addr: String, prefix: Int): String? {
        if (prefix !in 0..30) return null
        val a = parseIpv4(addr) ?: return null
        val mask = if (prefix == 0) 0 else (-1 shl (32 - prefix))
        return formatIpv4(a or mask.inv())
    }

    /**
     * Interfaces usable for LAN discovery (IPv4, not loopback/cellular/VPN), Wi-Fi first.
     * [excluded] = interface names the OS reports as cellular or VPN (they can have any name,
     * e.g. eth0 for the emulator's mobile data), dropped in addition to the name heuristics.
     */
    fun lanInterfaces(all: List<Iface>, excluded: Set<String> = emptySet()): List<Iface> =
        all.filter {
            it.kind != Kind.EXCLUDED && it.name !in excluded && parseIpv4(it.addr) != null &&
                !it.addr.startsWith("127.") && !it.addr.startsWith("169.254.") && it.addr != "0.0.0.0"
        }.sortedBy { it.kind.ordinal }

    /**
     * PROTOCOL.md "Network-state guidance": true when the phone has at least one up, non-loopback IPv4
     * interface that is not cellular/VPN. Being the hotspot (soft-AP / tethering) counts as usable.
     */
    fun hasUsableLan(all: List<Iface>, excluded: Set<String> = emptySet()) = lanInterfaces(all, excluded).isNotEmpty()

    /** True when the phone itself is serving a hotspot / tethering network. */
    fun isHotspot(all: List<Iface>, excluded: Set<String> = emptySet()) = lanInterfaces(all, excluded).any { it.kind == Kind.HOTSPOT || it.kind == Kind.USB || it.kind == Kind.BLUETOOTH }

    /** Stable signature to detect interface changes (tethering on/off, Wi-Fi switch). */
    fun signature(all: List<Iface>, excluded: Set<String> = emptySet()) = lanInterfaces(all, excluded).map { "${it.name}=${it.addr}/${it.prefix}" }.sorted().joinToString(",")

    /** Display label for a peer's `platform` value (PROTOCOL.md "Device identity"). Unknown → generic computer. */
    fun platformLabel(platform: String, manual: Boolean = false): String = when (platform.lowercase()) {
        "mac" -> "Mac"
        "android" -> "Android"
        "windows" -> "Windows"
        "linux" -> "Linux"
        "cli" -> "Computer"
        else -> if (manual) "Added by IP" else "Computer"
    }
}
