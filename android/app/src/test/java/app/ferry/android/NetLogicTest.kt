package app.ferry.android

import app.ferry.android.NetLogic.Iface
import app.ferry.android.NetLogic.Kind
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NetLogicTest {
    @Test fun broadcastMath() {
        assertEquals("192.168.1.255", NetLogic.broadcastOf("192.168.1.43", 24))
        assertEquals("10.42.0.255", NetLogic.broadcastOf("10.42.0.1", 24))
        assertEquals("192.168.43.255", NetLogic.broadcastOf("192.168.43.1", 24))
        assertEquals("10.191.255.255", NetLogic.broadcastOf("10.180.12.1", 12))
        assertEquals("172.20.10.15", NetLogic.broadcastOf("172.20.10.1", 28)) // iPhone-style /28 hotspot
        assertEquals("192.168.0.127", NetLogic.broadcastOf("192.168.0.5", 25))
        assertEquals("255.255.255.255", NetLogic.broadcastOf("1.2.3.4", 0))
        assertNull(NetLogic.broadcastOf("10.0.0.1", 31))
        assertNull(NetLogic.broadcastOf("10.0.0.1", 32))
        assertNull(NetLogic.broadcastOf("not.an.ip.x", 24))
        assertNull(NetLogic.broadcastOf("300.1.1.1", 24))
    }

    @Test fun kernelBroadcastPreferredUnlessZero() {
        assertEquals("10.1.1.255", Iface("ap0", "10.1.1.1", 24, "10.1.1.255").broadcast)
        assertEquals("10.1.1.255", Iface("ap0", "10.1.1.1", 24, "0.0.0.0").broadcast)
        assertEquals("10.1.1.255", Iface("ap0", "10.1.1.1", 24, null).broadcast)
    }

    @Test fun classification() {
        assertEquals(Kind.WIFI, NetLogic.kind("wlan0"))
        for (n in listOf("ap0", "ap1", "swlan0", "softap0", "wlan1", "wlan2", "wifi_ap0")) assertEquals(n, Kind.HOTSPOT, NetLogic.kind(n))
        for (n in listOf("rndis0", "usb0", "ncm0")) assertEquals(n, Kind.USB, NetLogic.kind(n))
        assertEquals(Kind.BLUETOOTH, NetLogic.kind("bt-pan"))
        assertEquals(Kind.ETHERNET, NetLogic.kind("eth0"))
        assertEquals(Kind.WIFI_DIRECT, NetLogic.kind("p2p-wlan0-0"))
        for (n in listOf("lo", "rmnet_data0", "rmnet0", "ccmni0", "v4-rmnet_data0", "tun0", "dummy0", "ipsec0", "clat4"))
            assertEquals(n, Kind.EXCLUDED, NetLogic.kind(n))
    }

    @Test fun hotspotOnlyNoWifiNoCellular() {
        // Phone is the hotspot, mobile data off: only ap0 (+ loopback/dummy)
        val all = listOf(Iface("lo", "127.0.0.1", 8), Iface("dummy0", "192.0.0.4", 32), Iface("ap0", "10.226.115.1", 24))
        val lan = NetLogic.lanInterfaces(all)
        assertEquals(listOf("ap0"), lan.map { it.name })
        assertEquals("10.226.115.255", lan[0].broadcast)
        assertTrue(NetLogic.isHotspot(all))
    }

    @Test fun wifiPlusHotspotPlusCellular() {
        val all = listOf(
            Iface("rmnet_data1", "100.71.2.3", 30), Iface("wlan1", "192.168.86.1", 24),
            Iface("wlan0", "192.168.1.43", 24), Iface("rndis0", "192.168.42.129", 24),
        )
        val lan = NetLogic.lanInterfaces(all)
        assertEquals(listOf("wlan0", "wlan1", "rndis0"), lan.map { it.name }) // Wi-Fi first
        assertEquals(listOf("192.168.1.255", "192.168.86.255", "192.168.42.255"), lan.map { it.broadcast })
        assertTrue(NetLogic.isHotspot(all))
    }

    @Test fun plainWifiIsNotHotspot() {
        val all = listOf(Iface("wlan0", "192.168.1.43", 24), Iface("rmnet0", "10.1.2.3", 8))
        assertFalse(NetLogic.isHotspot(all))
        assertEquals(1, NetLogic.lanInterfaces(all).size)
    }

    @Test fun linkLocalIgnoredAndSignatureChanges() {
        val a = listOf(Iface("wlan0", "192.168.1.43", 24), Iface("eth0", "169.254.3.4", 16))
        assertEquals(1, NetLogic.lanInterfaces(a).size)
        val b = a + Iface("ap0", "10.0.0.1", 24)
        assertTrue(NetLogic.signature(a) != NetLogic.signature(b))
        assertEquals(NetLogic.signature(b), NetLogic.signature(b.reversed()))
    }

    @Test fun usableLanNetworkGuidance() {
        // nothing / only loopback / only cellular / only VPN → no usable local network
        assertFalse(NetLogic.hasUsableLan(emptyList()))
        assertFalse(NetLogic.hasUsableLan(listOf(Iface("lo", "127.0.0.1", 8))))
        assertFalse(NetLogic.hasUsableLan(listOf(Iface("rmnet_data0", "100.64.3.2", 30), Iface("v4-rmnet_data0", "192.0.0.4", 32))))
        assertFalse(NetLogic.hasUsableLan(listOf(Iface("tun0", "10.8.0.2", 24))))
        // mobile data on an unusual name (emulator: eth0) excluded via the OS-reported cellular interface set
        assertFalse(NetLogic.hasUsableLan(listOf(Iface("eth0", "10.0.2.15", 24)), setOf("eth0")))
        assertFalse(NetLogic.hasUsableLan(listOf(Iface("wlan0", "169.254.10.2", 16))))
        // Wi-Fi client, own hotspot, USB tethering → usable
        assertTrue(NetLogic.hasUsableLan(listOf(Iface("wlan0", "192.168.1.43", 24), Iface("rmnet0", "100.64.3.2", 30))))
        assertTrue(NetLogic.hasUsableLan(listOf(Iface("ap0", "10.137.12.1", 24), Iface("rmnet0", "100.64.3.2", 30))))
        assertTrue(NetLogic.hasUsableLan(listOf(Iface("wlan1", "192.168.43.1", 24))))
        assertTrue(NetLogic.hasUsableLan(listOf(Iface("rndis0", "192.168.42.129", 24))))
        assertTrue(NetLogic.hasUsableLan(listOf(Iface("wlan0", "10.0.2.16", 24), Iface("eth0", "10.0.2.15", 24)), setOf("eth0")))
    }

    @Test fun platformLabels() {
        assertEquals("Windows", NetLogic.platformLabel("windows"))
        assertEquals("Mac", NetLogic.platformLabel("mac"))
        assertEquals("Android", NetLogic.platformLabel("android"))
        assertEquals("Computer", NetLogic.platformLabel("cli"))
        assertEquals("Computer", NetLogic.platformLabel("beos"))
        assertEquals("Computer", NetLogic.platformLabel(""))
        assertEquals("Added by IP", NetLogic.platformLabel("unknown", manual = true))
    }
}
