import Darwin
import Foundation
import dnssd
import Network

/// A nearby Ferry device.
public struct Peer: Identifiable, Sendable, Hashable {
    public let id: String
    public var name: String
    public var platform: String
    public var host: String
    public var port: UInt16
    public var viaBonjour: Bool
    public var viaBeacon: Bool

    public init(id: String, name: String, platform: String, host: String, port: UInt16,
                viaBonjour: Bool = false, viaBeacon: Bool = false) {
        self.id = id
        self.name = name
        self.platform = platform
        self.host = host
        self.port = port
        self.viaBonjour = viaBonjour
        self.viaBeacon = viaBeacon
    }
}

/// Finds peers via Bonjour (`_ferry._tcp`) and the UDP beacon on 47001, and advertises us on both.
/// Peers are deduplicated by `id`. `onChange` is delivered on the main queue.
public final class Discovery: @unchecked Sendable {
    public var onChange: (([Peer]) -> Void)?
    /// Diagnostic log lines (background thread).
    public var log: ((String) -> Void)?
    /// Bonjour browse/register error (e.g. `kDNSServiceErr_PolicyDenied` when Local Network
    /// access is denied). Main queue. 0 = recovered.
    public var onBonjourError: ((Int32) -> Void)?
    /// The set of usable IPv4 addresses changed (network switch, hotspot joined…). Main queue.
    public var onInterfacesChange: (([Net.Interface]) -> Void)?

    private let q = DispatchQueue(label: "ferry.discovery")
    private var identity: LocalIdentity
    /// UDP beacon port (47001; a different one only for isolated test instances).
    private let udpPort: UInt16
    private var advertising = true
    private var running = false

    // Peer table
    private struct Record {
        var name: String
        var platform: String
        var host: String
        var port: UInt16
        var bonjourInstance: String?
        var lastBeacon: TimeInterval?
        var confirmed: TimeInterval
    }
    private var records: [String: Record] = [:]
    private var published: [Peer] = []

    // UDP beacon
    private var udpFD: Int32 = -1
    private var timer: DispatchSourceTimer?
    private var tick = 0

    // Bonjour
    private var registerRef: DNSServiceRef?
    private var browseRef: DNSServiceRef?
    private var services: [String: Set<UInt32>] = [:]       // instance name → interfaces
    private var serviceIds: [String: String] = [:]          // instance name → peer id
    private var resolves: [String: ResolveOp] = [:]         // instance name → op
    private var lastBonjourError: Int32 = 0

    // Network changes
    private var pathMonitor: NWPathMonitor?
    private var interfaceKey = ""

    public init(identity: LocalIdentity, udpPort: UInt16 = FerryProtocol.udpPort) {
        self.identity = identity
        self.udpPort = udpPort
    }

    public var peers: [Peer] { q.sync { published } }

    public func start() {
        q.async { [self] in
            guard !running else { return }
            running = true
            openUDP()
            startBrowse()
            if advertising { register() }
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now(), repeating: 1.0, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.onTimer() }
            t.resume()
            timer = t
            // Re-enumerate interfaces and re-announce whenever the network changes. Internet
            // reachability is irrelevant: an "unsatisfied" path (hotspot without internet) is fine.
            let m = NWPathMonitor()
            m.pathUpdateHandler = { [weak self] _ in self?.q.async { self?.networkChanged(force: true) } }
            m.start(queue: q)
            pathMonitor = m
            networkChanged(force: true)
        }
    }

    private func networkChanged(force: Bool) {
        let ifs = Net.ipv4Interfaces()
        let key = ifs.map { "\($0.name)=\($0.address)/\($0.broadcast ?? "")" }.sorted().joined(separator: ",")
        guard key != interfaceKey || force else { return }
        let changed = key != interfaceKey
        interfaceKey = key
        if changed {
            log?("interfaces: \(key.isEmpty ? "none" : key)")
            let cb = onInterfacesChange
            DispatchQueue.main.async { cb?(ifs) }
            if running && advertising { sendAnnounce() }
            if running && changed && browseRef != nil { restartBrowse() }
        }
    }

    /// "Refresh"/"Scan": drop beacon-only peers, send 3 announces 300 ms apart, restart the Bonjour
    /// browse. Bonjour peers that are not re-confirmed within 5 s are dropped too.
    public func refresh() {
        q.async { [self] in
            guard running else { return }
            let started = now()
            for (id, r) in records where r.bonjourInstance == nil { records[id] = nil }
            publish()
            for k in 0..<3 {
                q.asyncAfter(deadline: .now() + .milliseconds(300 * k)) { [weak self] in self?.sendAnnounce() }
            }
            restartBrowse()
            if advertising { register() }
            q.asyncAfter(deadline: .now() + 5) { [weak self] in self?.dropUnconfirmed(since: started) }
        }
    }

    private func restartBrowse() {
        if let b = browseRef { DNSServiceRefDeallocate(b); browseRef = nil }
        for op in resolves.values { op.cancel() }
        resolves.removeAll()
        services.removeAll()
        startBrowse()
    }

    private func dropUnconfirmed(since t: TimeInterval) {
        var changed = false
        for (id, r) in records where r.confirmed < t {
            let beaconAlive = r.lastBeacon.map { now() - $0 < FerryProtocol.beaconPeerTTL } ?? false
            if !beaconAlive { records[id] = nil; changed = true }
        }
        // Keep instance→id links only for services the new browse reported.
        serviceIds = serviceIds.filter { services[$0.key] != nil }
        if changed { publish() }
    }

    /// Looks up a peer by id (thread-safe). Used to re-resolve a device whose IP may have changed.
    public func peer(id: String) -> Peer? { q.sync { published.first { $0.id == id } } }

    fileprivate func bonjourError(_ err: Int32) {
        guard err != lastBonjourError else { return }
        lastBonjourError = err
        if err != 0 { log?("bonjour error \(err)") }
        let cb = onBonjourError
        DispatchQueue.main.async { cb?(err) }
    }

    public func stop() {
        q.sync {
            running = false
            timer?.cancel(); timer = nil
            pathMonitor?.cancel(); pathMonitor = nil
            unregister()
            if let b = browseRef { DNSServiceRefDeallocate(b); browseRef = nil }
            for op in resolves.values { op.cancel() }
            resolves.removeAll()
            if udpFD >= 0 { close(udpFD); udpFD = -1 }
        }
    }

    /// When false we stop advertising (Bonjour + announces/replies) but keep discovering others.
    public func setAdvertising(_ on: Bool) {
        q.async { [self] in
            guard on != advertising else { return }
            advertising = on
            guard running else { return }
            if on { register(); sendAnnounce() } else { unregister() }
        }
    }

    public func updateIdentity(_ id: LocalIdentity) {
        q.async { [self] in
            guard id != identity else { return }
            identity = id
            if running && advertising { unregister(); register(); sendAnnounce() }
        }
    }

    /// Sends a unicast announce to `host:47001`; a Ferry device there replies with its identity.
    public func probe(host: String) {
        q.async { [self] in sendAnnounce(to: [host], type: "announce") }
    }

    // MARK: - Peer table

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func upsert(id: String, name: String, platform: String, host: String, port: UInt16,
                        bonjourInstance: String? = nil, beacon: Bool) {
        guard id != identity.id, !id.isEmpty else { return }
        let t = now()
        var r = records[id] ?? Record(name: name, platform: platform, host: host, port: port, confirmed: t)
        if !name.isEmpty { r.name = name }
        if !platform.isEmpty { r.platform = platform }
        // Prefer the most recently confirmed address.
        r.host = host
        r.port = port
        r.confirmed = t
        if beacon { r.lastBeacon = t }
        if let b = bonjourInstance { r.bonjourInstance = b }
        records[id] = r
        publish()
    }

    private func publish() {
        let t = now()
        var list: [Peer] = []
        for (id, r) in records {
            let beaconAlive = r.lastBeacon.map { t - $0 < FerryProtocol.beaconPeerTTL } ?? false
            if r.bonjourInstance == nil && !beaconAlive { continue }
            list.append(Peer(id: id, name: r.name, platform: r.platform, host: r.host, port: r.port,
                             viaBonjour: r.bonjourInstance != nil, viaBeacon: beaconAlive))
        }
        list.sort { ($0.name.localizedLowercase, $0.id) < ($1.name.localizedLowercase, $1.id) }
        guard list != published else { return }
        published = list
        let cb = onChange
        DispatchQueue.main.async { cb?(list) }
    }

    private func onTimer() {
        tick += 1
        // Re-enumerate interfaces every 3 s as well: NWPathMonitor does not report every change
        // (e.g. DHCP finishing on a hotspot, or an address change on the same path).
        if tick % 3 == 0 { networkChanged(force: false) }
        if tick % Int(FerryProtocol.beaconInterval) == 1 || FerryProtocol.beaconInterval <= 1 {
            if advertising { sendAnnounce() }
        }
        // Drop expired beacon-only peers.
        let t = now()
        var changed = false
        for (id, r) in records where r.bonjourInstance == nil {
            if let lb = r.lastBeacon, t - lb >= FerryProtocol.beaconPeerTTL {
                records[id] = nil
                changed = true
            }
        }
        if changed { publish() } else if tick % 2 == 0 { publish() }
    }

    // MARK: - UDP beacon

    private func openUDP() {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { log?("udp socket failed"); return }
        var one: Int32 = 1
        let il = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, il)
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, il)
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, il)
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = udpPort.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        if !ok { log?("cannot bind UDP \(udpPort): \(String(cString: strerror(errno))) — announce only") }
        udpFD = fd
        let t = Thread { [weak self] in self?.udpLoop(fd: fd) }
        t.name = "ferry.beacon"
        t.qualityOfService = .utility
        t.start()
    }

    private func udpLoop(fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            var from = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
            }
            let stillOpen: Bool = q.sync { udpFD == fd }
            if !stillOpen { return }
            if n <= 0 {
                if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { usleep(200_000) }
                continue
            }
            let ip = withUnsafePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Net.string(from: $0) }
            }
            guard let ip else { continue }
            let data = Data(buf[0..<n])
            q.async { [weak self] in self?.handleDatagram(data, from: ip) }
        }
    }

    private func handleDatagram(_ data: Data, from ip: String) {
        guard let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (m["app"] as? String) == "ferry",
              let id = m["id"] as? String, id != identity.id,
              let type = m["type"] as? String, type == "announce" || type == "reply" else { return }
        // Answer every announce from another device, even one that is only discovering
        // (port 0, e.g. `ferry.py discover`) — it still needs to learn about us.
        if type == "announce" && advertising {
            sendAnnounce(to: [ip], type: "reply")
        }
        // Only devices that can actually receive (valid port) go into the peer table.
        guard let portNum = jsonInt64(m["port"]), portNum > 0, portNum <= 65535 else { return }
        let isNew = records[id] == nil
        upsert(id: id, name: (m["name"] as? String) ?? "", platform: (m["platform"] as? String) ?? "",
               host: ip, port: UInt16(portNum), beacon: true)
        if isNew { log?("beacon: \(m["name"] ?? "?") at \(ip):\(portNum)") }
    }

    private func beaconPayload(_ type: String) -> Data? {
        let obj: [String: Any] = ["app": "ferry", "v": 1, "type": type, "id": identity.id,
                                  "name": identity.name, "platform": identity.platform, "port": Int(identity.port)]
        return try? JSON.encode(obj)
    }

    private func sendAnnounce() {
        sendAnnounce(to: Net.announceTargets(Net.ipv4Interfaces()), type: "announce")
    }

    private func sendAnnounce(to targets: [String], type: String) {
        guard udpFD >= 0, let payload = beaconPayload(type) else { return }
        for t in targets {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = udpPort.bigEndian
            guard inet_pton(AF_INET, t, &addr.sin_addr) == 1 else { continue }
            let r = payload.withUnsafeBytes { raw in
                withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(udpFD, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            // Non-fatal: with no default route (hotspot without internet) 255.255.255.255 fails with
            // ENETUNREACH/EHOSTUNREACH while the directed broadcasts still work. Keep going.
            if r < 0 && tick < 3 { log?("announce to \(t) failed: \(String(cString: strerror(errno)))") }
        }
    }

    // MARK: - Bonjour (dns_sd)

    private func register() {
        unregister()
        var txt = TXTRecordRef()
        TXTRecordCreate(&txt, 0, nil)
        defer { TXTRecordDeallocate(&txt) }
        func set(_ k: String, _ v: String) {
            var bytes = Array(Sanitizer.trimUTF8(v, maxBytes: 240).utf8)
            _ = TXTRecordSetValue(&txt, k, UInt8(bytes.count), &bytes)
        }
        set("id", identity.id)
        set("name", identity.name)
        set("platform", identity.platform)
        set("v", "1")
        var ref: DNSServiceRef?
        let instance = Sanitizer.trimUTF8(identity.name, maxBytes: 63)
        let err = DNSServiceRegister(&ref, 0, 0, instance, FerryProtocol.serviceType, nil, nil,
                                     identity.port.bigEndian, TXTRecordGetLength(&txt), TXTRecordGetBytesPtr(&txt),
                                     registerReply, nil)
        guard err == kDNSServiceErr_NoError, let ref else {
            log?("bonjour register failed: \(err)")
            return
        }
        DNSServiceSetDispatchQueue(ref, q)
        registerRef = ref
    }

    private func unregister() {
        if let r = registerRef { DNSServiceRefDeallocate(r); registerRef = nil }
    }

    private func startBrowse() {
        var ref: DNSServiceRef?
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let err = DNSServiceBrowse(&ref, 0, 0, FerryProtocol.serviceType, nil, browseReply, ctx)
        guard err == kDNSServiceErr_NoError, let ref else {
            log?("bonjour browse failed: \(err)")
            bonjourError(err)
            return
        }
        DNSServiceSetDispatchQueue(ref, q)
        browseRef = ref
    }

    fileprivate func browseEvent(add: Bool, name: String, type: String, domain: String, ifIndex: UInt32) {
        if add {
            services[name, default: []].insert(ifIndex)
            if resolves[name] == nil {
                let op = ResolveOp(owner: self, instance: name, type: type, domain: domain, ifIndex: ifIndex)
                resolves[name] = op
                op.start(on: q)
                q.asyncAfter(deadline: .now() + 10) { [weak self, weak op] in
                    guard let self, let op, self.resolves[name] === op else { return }
                    op.cancel()
                    self.resolves[name] = nil
                }
            }
        } else {
            services[name]?.remove(ifIndex)
            if services[name]?.isEmpty ?? true {
                services[name] = nil
                resolves[name]?.cancel()
                resolves[name] = nil
                if let id = serviceIds.removeValue(forKey: name), var r = records[id], r.bonjourInstance == name {
                    r.bonjourInstance = nil
                    records[id] = r
                    publish()
                }
            }
        }
    }

    fileprivate func resolved(_ op: ResolveOp, host: String) {
        guard resolves[op.instance] === op else { return }
        resolves[op.instance] = nil
        op.cancel()
        guard services[op.instance] != nil, let id = op.peerId, id != identity.id else { return }
        serviceIds[op.instance] = id
        upsert(id: id, name: op.peerName ?? op.instance, platform: op.platform ?? "", host: host,
               port: op.port, bonjourInstance: op.instance, beacon: false)
    }
}

// MARK: - dns_sd plumbing

private let registerReply: DNSServiceRegisterReply = { _, _, _, _, _, _, _ in }

private let browseReply: DNSServiceBrowseReply = { _, flags, ifIndex, err, name, regtype, domain, ctx in
    guard let ctx else { return }
    let d = Unmanaged<Discovery>.fromOpaque(ctx).takeUnretainedValue()
    d.bonjourError(err == kDNSServiceErr_NoError ? 0 : err)
    guard err == kDNSServiceErr_NoError, let name, let regtype, let domain else { return }
    d.browseEvent(add: flags & kDNSServiceFlagsAdd != 0, name: String(cString: name),
                  type: String(cString: regtype), domain: String(cString: domain), ifIndex: ifIndex)
}

private let resolveReply: DNSServiceResolveReply = { _, _, ifIndex, err, _, host, port, txtLen, txt, ctx in
    guard let ctx else { return }
    let op = Unmanaged<ResolveOp>.fromOpaque(ctx).takeUnretainedValue()
    guard err == kDNSServiceErr_NoError, let host else { return }
    op.didResolve(host: String(cString: host), port: UInt16(bigEndian: port), ifIndex: ifIndex,
                  txtLen: txtLen, txt: txt)
}

private let addrReply: DNSServiceGetAddrInfoReply = { _, flags, _, err, _, addr, _, ctx in
    guard let ctx else { return }
    let op = Unmanaged<ResolveOp>.fromOpaque(ctx).takeUnretainedValue()
    guard err == kDNSServiceErr_NoError, flags & kDNSServiceFlagsAdd != 0, let addr,
          let ip = Net.string(from: addr), !ip.hasPrefix("169.254.") else { return }
    op.didGetAddress(ip)
}

private final class ResolveOp {
    weak var owner: Discovery?
    let instance: String
    let type: String
    let domain: String
    let ifIndex: UInt32
    var resolveRef: DNSServiceRef?
    var addrRef: DNSServiceRef?
    var peerId: String?
    var peerName: String?
    var platform: String?
    var port: UInt16 = 0
    var queue: DispatchQueue?

    init(owner: Discovery, instance: String, type: String, domain: String, ifIndex: UInt32) {
        self.owner = owner
        self.instance = instance
        self.type = type
        self.domain = domain
        self.ifIndex = ifIndex
    }

    func start(on q: DispatchQueue) {
        queue = q
        var ref: DNSServiceRef?
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if DNSServiceResolve(&ref, 0, ifIndex, instance, type, domain, resolveReply, ctx) == kDNSServiceErr_NoError,
           let ref {
            DNSServiceSetDispatchQueue(ref, q)
            resolveRef = ref
        }
    }

    func didResolve(host: String, port: UInt16, ifIndex: UInt32, txtLen: UInt16, txt: UnsafePointer<UInt8>?) {
        self.port = port
        if let txt {
            func value(_ key: String) -> String? {
                var len: UInt8 = 0
                guard let p = TXTRecordGetValuePtr(txtLen, txt, key, &len) else { return nil }
                return String(decoding: UnsafeRawBufferPointer(start: p, count: Int(len)), as: UTF8.self)
            }
            peerId = value("id")
            peerName = value("name")
            platform = value("platform")
        }
        guard addrRef == nil, let q = queue else { return }
        var ref: DNSServiceRef?
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if DNSServiceGetAddrInfo(&ref, 0, ifIndex, DNSServiceProtocol(kDNSServiceProtocol_IPv4), host, addrReply, ctx)
            == kDNSServiceErr_NoError, let ref {
            DNSServiceSetDispatchQueue(ref, q)
            addrRef = ref
        }
    }

    func didGetAddress(_ ip: String) {
        // Defer so we never deallocate a ref from inside its own callback.
        queue?.async { [self] in owner?.resolved(self, host: ip) }
    }

    func cancel() {
        if let r = resolveRef { DNSServiceRefDeallocate(r); resolveRef = nil }
        if let a = addrRef { DNSServiceRefDeallocate(a); addrRef = nil }
    }
}
