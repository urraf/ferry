import Darwin
@testable import FerryCore
import Foundation
import Testing

@Suite("Interfaces and broadcast addresses")
struct InterfaceTests {
    let upBcast = Int32(IFF_UP | IFF_BROADCAST | IFF_RUNNING)

    @Test func broadcastFromNetmask() {
        #expect(Net.broadcastAddress("192.168.43.17", netmask: "255.255.255.0") == "192.168.43.255")
        #expect(Net.broadcastAddress("10.1.2.3", netmask: "255.0.0.0") == "10.255.255.255")
        #expect(Net.broadcastAddress("172.20.10.2", netmask: "255.255.255.240") == "172.20.10.15") // iPhone/Android hotspot /28
        #expect(Net.broadcastAddress("192.168.1.9", netmask: "255.255.252.0") == "192.168.3.255")
    }

    @Test func broadcastRejectsBadInput() {
        #expect(Net.broadcastAddress("192.168.1.9", netmask: "255.255.255.255") == nil) // /32
        #expect(Net.broadcastAddress("192.168.1.9", netmask: "255.255.255.254") == nil) // /31
        #expect(Net.broadcastAddress("192.168.1.9", netmask: "255.0.255.0") == nil)     // non-contiguous
        #expect(Net.broadcastAddress("192.168.1.9", netmask: "0.0.0.0") == nil)
        #expect(Net.broadcastAddress("nope", netmask: "255.255.255.0") == nil)
    }

    @Test func interfaceFiltering() {
        // Loopback and down interfaces are skipped.
        #expect(Net.makeInterface(name: "lo0", address: "127.0.0.1", netmask: "255.0.0.0", kernelBroadcast: nil,
                                  flags: Int32(IFF_UP | IFF_LOOPBACK)) == nil)
        #expect(Net.makeInterface(name: "en1", address: "192.168.1.5", netmask: "255.255.255.0",
                                  kernelBroadcast: "192.168.1.255", flags: Int32(IFF_BROADCAST)) == nil)
        // Kernel broadcast is used when sane.
        let wifi = Net.makeInterface(name: "en0", address: "192.168.1.5", netmask: "255.255.255.0",
                                     kernelBroadcast: "192.168.1.255", flags: upBcast)
        #expect(wifi?.broadcast == "192.168.1.255")
        // Missing kernel broadcast (seen on some hotspot links) → derived from the netmask.
        let hotspot = Net.makeInterface(name: "en0", address: "10.42.0.37", netmask: "255.255.255.0",
                                        kernelBroadcast: nil, flags: upBcast)
        #expect(hotspot?.broadcast == "10.42.0.255")
        // Bogus kernel broadcast (0.0.0.0 or own address) → derived.
        let bogus = Net.makeInterface(name: "en0", address: "10.42.0.37", netmask: "255.255.255.0",
                                      kernelBroadcast: "0.0.0.0", flags: upBcast)
        #expect(bogus?.broadcast == "10.42.0.255")
        // Point-to-point (VPN utun): listed, but no broadcast.
        let vpn = Net.makeInterface(name: "utun3", address: "10.8.0.2", netmask: "255.255.255.255",
                                    kernelBroadcast: nil, flags: Int32(IFF_UP | IFF_POINTOPOINT))
        #expect(vpn != nil && vpn?.broadcast == nil)
    }

    @Test func announceTargetsIncludeEveryInterface() {
        let ifs = [
            Net.Interface(name: "en0", address: "192.168.43.17", broadcast: "192.168.43.255"),  // phone hotspot
            Net.Interface(name: "en7", address: "10.0.0.4", broadcast: "10.0.0.255"),            // USB ethernet
            Net.Interface(name: "bridge0", address: "192.168.2.1", broadcast: "192.168.2.255"),
            Net.Interface(name: "en8", address: "10.0.0.9", broadcast: "10.0.0.255"),            // duplicate subnet
            Net.Interface(name: "utun0", address: "10.8.0.2", broadcast: nil),
        ]
        let t = Net.announceTargets(ifs)
        #expect(t == ["255.255.255.255", "192.168.43.255", "10.0.0.255", "192.168.2.255"])
        // With no interfaces (no route at all) we still try the limited broadcast.
        #expect(Net.announceTargets([]) == ["255.255.255.255"])
    }

    @Test func usableLocalNetwork() {
        func i(_ n: String, _ a: String) -> Net.Interface { Net.Interface(name: n, address: a, broadcast: nil) }
        #expect(Net.isLocalNetwork(i("en0", "192.168.1.12")))            // Wi-Fi
        #expect(Net.isLocalNetwork(i("en0", "172.20.10.2")))             // iPhone hotspot
        #expect(Net.isLocalNetwork(i("en0", "10.42.0.37")))              // Android hotspot
        #expect(Net.isLocalNetwork(i("en7", "10.0.0.4")))                // USB Ethernet
        #expect(Net.isLocalNetwork(i("bridge100", "192.168.2.1")))       // Internet Sharing
        #expect(!Net.isLocalNetwork(i("utun3", "10.8.0.2")))             // VPN
        #expect(!Net.isLocalNetwork(i("ipsec0", "10.9.0.2")))
        #expect(!Net.isLocalNetwork(i("ppp0", "10.9.0.3")))
        #expect(!Net.isLocalNetwork(i("vmnet1", "172.16.5.1")))          // VMware host-only
        #expect(!Net.isLocalNetwork(i("en0", "169.254.10.20")))          // self-assigned (no DHCP)
        #expect(!Net.isLocalNetwork(i("lo0", "127.0.0.1")))
        #expect(!Net.hasLocalNetwork([]))
        #expect(!Net.hasLocalNetwork([i("utun0", "10.8.0.2"), i("en0", "169.254.1.1")]))
        #expect(Net.hasLocalNetwork([i("utun0", "10.8.0.2"), i("en0", "192.168.1.12")]))
    }

    @Test func liveEnumerationIsSane() {
        for i in Net.ipv4Interfaces() {
            #expect(Net.ipv4(i.address) != nil)
            #expect(!i.address.hasPrefix("127."))
            if let b = i.broadcast { #expect(Net.ipv4(b) != nil) }
        }
    }
}

@Suite("v1.1 chunk math")
struct ChunkTests {
    @Test func chunkCounts() {
        let cs: Int64 = 4 << 20
        #expect(FerryV11.chunkCount(size: 0, chunkSize: cs) == 0)
        #expect(FerryV11.chunkCount(size: 1, chunkSize: cs) == 1)
        #expect(FerryV11.chunkCount(size: cs, chunkSize: cs) == 1)
        #expect(FerryV11.chunkCount(size: cs + 1, chunkSize: cs) == 2)
        #expect(FerryV11.chunkCount(size: Int64.max, chunkSize: 65536) == Int64.max / 65536 + 1)
        #expect(FerryV11.chunkCount(size: -1, chunkSize: cs) == nil)
        #expect(FerryV11.chunkCount(size: 5, chunkSize: 0) == nil)
    }

    @Test func chunkLengths() {
        let cs: Int64 = 100
        #expect(FerryV11.chunkLength(size: 250, chunkSize: cs, chunk: 0) == 100)
        #expect(FerryV11.chunkLength(size: 250, chunkSize: cs, chunk: 2) == 50)
        #expect(FerryV11.chunkLength(size: 250, chunkSize: cs, chunk: 3) == nil)
        #expect(FerryV11.chunkLength(size: 250, chunkSize: cs, chunk: -1) == nil)
        #expect(FerryV11.chunkLength(size: 0, chunkSize: cs, chunk: 0) == nil)
        #expect(FerryV11.chunkLength(size: Int64.max, chunkSize: 65536, chunk: Int64.max) == nil) // no overflow trap
        #expect(FerryV11.totalChunks([FileEntry(name: "a", size: Int64.max), FileEntry(name: "b", size: Int64.max)],
                                     chunkSize: 1) == nil)
    }

    @Test func chunkSetRanges() {
        var s = ChunkSet(count: 200)
        for i in [0, 1, 2, 5, 63, 64, 65, 66, 127, 128, 199] { s.insert(i) }
        #expect(s.rangesJSON == [[0, 3], [5, 6], [63, 67], [127, 129], [199, 200]])
        #expect(s.filled == 11)
        let again = s.insert(5), outOfRange = s.insert(200), negative = s.insert(-1)
        #expect(!again && !outOfRange && !negative)
        var full = ChunkSet(count: 130)
        full.insert(range: 0..<130)
        #expect(full.isComplete && full.rangesJSON == [[0, 130]])
    }

    @Test func untrustedRangesAreClamped() {
        var s = ChunkSet(count: 10)
        s.insert(rangesJSON: [[2, 4], [8, 1_000_000], [5, 5], [7, 3], [-1, 2], ["x", 3], [1], true, [0.5, 1]] as [Any])
        #expect(s.rangesJSON == [[2, 4], [8, 10]])
    }

    @Test func senderPlanSkipsHave() {
        let files = [FileEntry(name: "a", size: 250), FileEntry(name: "b", size: 0), FileEntry(name: "c", size: 100)]
        let have: [Any] = [["index": 0, "ranges": [[0, 1], [2, 3]]], ["index": 7, "ranges": [[0, 1]]], ["index": 2, "ranges": "x"]]
        let p = TransferClient.plan(files: files, chunkSize: 100, have: have)
        #expect(p.haveBytes == 150)
        #expect(p.missing == 2)
        #expect(p.ranges.map { [$0.file, Int($0.chunks.lowerBound), Int($0.chunks.upperBound)] } == [[0, 1, 2], [2, 0, 1]])
    }

    @Test func transferIdIsStable() {
        let a = FerryV11.transferId(senderId: "s", files: [("x/y.jpg", 10, 1700000000000)])
        #expect(a.count == 32 && FerryV11.isValidTransferId(a))
        #expect(a == FerryV11.transferId(senderId: "s", files: [("x/y.jpg", 10, 1700000000000)]))
        #expect(a != FerryV11.transferId(senderId: "s", files: [("x/y.jpg", 10, 1700000000001)]))
        #expect(!FerryV11.isValidTransferId("../../etc/passwd/aaaaaaaaaaaaaaaa"))
    }

    @Test func offerParsingIgnoresBadV11Fields() {
        let base: [String: Any] = ["type": "offer", "senderId": "s", "files": [["name": "a", "size": 5]], "text": NSNull()]
        var d = base
        d["caps"] = ["resume", "multistream"]; d["transferId"] = String(repeating: "a", count: 32); d["chunkSize"] = 4194304
        #expect(Offer.parse(d)?.wantsMultistream == true)
        d["chunkSize"] = 1
        #expect(Offer.parse(d)?.wantsMultistream == false)
        d["chunkSize"] = 4194304; d["transferId"] = "zz"
        #expect(Offer.parse(d)?.wantsMultistream == false)
        d["transferId"] = String(repeating: "a", count: 32); d["caps"] = "multistream"
        #expect(Offer.parse(d)?.wantsMultistream == false)
    }
}

@Suite("Resolver")
struct ResolverTests {
    @Test func partialDirIsReserved() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = DestinationResolver(root: dir)
        let p = try r.destination(for: ".ferry-partial/abc/state.json")
        #expect(p.contains("/_ferry-partial/"))
        #expect(!p.contains("/.ferry-partial/"))
        let q = try r.destination(for: ".ferry-partial")
        #expect(q.hasSuffix("/_ferry-partial (1)")) // collides with the folder above
    }
}
