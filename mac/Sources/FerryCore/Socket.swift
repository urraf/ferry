import Darwin
import Foundation

/// Thin blocking POSIX TCP socket used for transfers (on dedicated threads).
/// `cancel()` may be called from any thread and unblocks pending reads/writes.
public final class TCPSocket: @unchecked Sendable {
    public let fd: Int32
    public let remoteAddress: String
    private let lock = NSLock()
    private var closed = false
    private var cancelledFlag = false

    init(fd: Int32, remoteAddress: String) {
        self.fd = fd
        self.remoteAddress = remoteAddress
        TCPSocket.tune(fd)
    }

    deinit { close() }

    static func tune(_ fd: Int32) {
        var one: Int32 = 1
        var buf = Int32(FerryProtocol.socketBufferSize)
        let il = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, il)
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, il)
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, il)
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, il)
    }

    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelledFlag }
    public var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    /// Waits up to `timeout` for data (or EOF/error) to become readable. Never consumes bytes.
    public func waitReadable(timeout: TimeInterval) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let r = poll(&p, 1, Int32(max(0, timeout) * 1000))
            if r < 0 && errno == EINTR { continue }
            return r != 0
        }
    }

    /// Half-closes our sending side (the peer reads EOF after everything we wrote).
    public func shutdownWrite() {
        lock.lock(); defer { lock.unlock() }
        if !closed { Darwin.shutdown(fd, SHUT_WR) }
    }

    /// After `shutdownWrite`, waits until the peer closes too (it has then processed everything
    /// we sent). Returns false on timeout or unexpected data.
    @discardableResult
    public func waitForPeerClose(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var b = [UInt8](repeating: 0, count: 512)
        while Date() < deadline {
            guard waitReadable(timeout: min(0.5, max(0, deadline.timeIntervalSinceNow))) else { continue }
            let n = Darwin.read(fd, &b, b.count)
            if n == 0 { return true }
            if n < 0 { return errno == ECONNRESET || errno == ENOTCONN }
        }
        return false
    }

    /// Aborts the connection: pending I/O on other threads fails promptly.
    public func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelledFlag = true
        // Under the lock so close() cannot release (and the OS reuse) the fd in between.
        if !closed { Darwin.shutdown(fd, SHUT_RDWR) }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if closed { return }
        closed = true
        Darwin.close(fd)
    }

    public func setTimeouts(receive: TimeInterval?, send: TimeInterval? = nil) {
        func apply(_ opt: Int32, _ t: TimeInterval) {
            var tv = timeval(tv_sec: Int(t), tv_usec: Int32((t - floor(t)) * 1_000_000))
            setsockopt(fd, SOL_SOCKET, opt, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        if let r = receive { apply(SO_RCVTIMEO, r) }
        if let s = send { apply(SO_SNDTIMEO, s) }
    }

    private func ioError(_ op: String) -> FerryError {
        let e = errno
        if isCancelled { return .cancelled }
        if e == EAGAIN || e == EWOULDBLOCK { return .timedOut }
        if e == EPIPE || e == ECONNRESET || e == ENOTCONN { return .closed }
        return .io("\(op) failed: \(String(cString: strerror(e)))")
    }

    // MARK: Writing

    public func writeAll(_ ptr: UnsafeRawPointer, _ count: Int) throws {
        var off = 0
        var nobufsSince: TimeInterval?
        while off < count {
            let n = Darwin.write(fd, ptr + off, count - off)
            if n < 0 {
                if errno == EINTR { continue }
                // ENOBUFS = the kernel is momentarily out of network buffers (memory pressure,
                // many parallel streams). Transient: back off briefly instead of failing the transfer.
                if errno == ENOBUFS && !isCancelled {
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - (nobufsSince ?? now) < 10 {
                        if nobufsSince == nil { nobufsSince = now }
                        usleep(2_000)
                        continue
                    }
                }
                throw ioError("send")
            }
            nobufsSince = nil
            if n == 0 { throw FerryError.closed }
            off += n
        }
        if isCancelled { throw FerryError.cancelled }
    }

    public func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            try writeAll(base, raw.count)
        }
    }

    public func writeFrame(_ obj: [String: Any]) throws {
        let body = try JSON.encode(obj)
        guard body.count <= FerryProtocol.maxFrame else {
            throw FerryError.badFrame("frame too large (\(body.count) bytes, limit \(FerryProtocol.maxFrame))")
        }
        var len = UInt32(body.count).bigEndian
        var packet = Data(bytes: &len, count: 4)
        packet.append(body)
        try writeAll(packet)
    }

    // MARK: Reading

    /// Reads up to `max` bytes. Returns 0 on orderly EOF.
    public func readSome(_ ptr: UnsafeMutableRawPointer, max: Int) throws -> Int {
        while true {
            let n = Darwin.read(fd, ptr, max)
            if n < 0 {
                if errno == EINTR { continue }
                throw ioError("receive")
            }
            if isCancelled { throw FerryError.cancelled }
            return n
        }
    }

    public func readExact(_ ptr: UnsafeMutableRawPointer, _ count: Int) throws {
        var off = 0
        while off < count {
            let n = try readSome(ptr + off, max: count - off)
            if n == 0 { throw FerryError.closed }
            off += n
        }
    }

    public func readExact(_ count: Int) throws -> Data {
        var d = Data(count: count)
        if count == 0 { return d }
        try d.withUnsafeMutableBytes { raw in try readExact(raw.baseAddress!, count) }
        return d
    }

    public func readFrame() throws -> [String: Any] {
        let hdr = try readExact(4)
        let len = hdr.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard len <= FerryProtocol.maxFrame else { throw FerryError.badFrame("frame too large (\(len) bytes)") }
        let body = try readExact(len)
        return try JSON.decodeObject(body)
    }

    /// True if the peer has closed its side (or the socket errored) — used while
    /// a human is deciding so a withdrawn offer can be dismissed. Never blocks.
    public func peerHasClosed() -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let r = poll(&p, 1, 0)
        if r <= 0 { return false }
        if p.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { return true }
        var b: UInt8 = 0
        let n = recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT)
        return n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK)
    }

    // MARK: Connecting

    /// Connects to host:port (IPv4 preferred) with a timeout.
    public static func connect(host: String, port: UInt16, timeout: TimeInterval = 10) throws -> TCPSocket {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var res: UnsafeMutablePointer<addrinfo>?
        let cleanHost = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        let rc = getaddrinfo(cleanHost, String(port), &hints, &res)
        guard rc == 0, let first = res else {
            throw FerryError.connectFailed("cannot resolve \(host): \(String(cString: gai_strerror(rc)))")
        }
        defer { freeaddrinfo(first) }
        var candidates: [UnsafeMutablePointer<addrinfo>] = []
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let c = cur { candidates.append(c); cur = c.pointee.ai_next }
        candidates.sort { ($0.pointee.ai_family == AF_INET ? 0 : 1) < ($1.pointee.ai_family == AF_INET ? 0 : 1) }

        var lastError = "no addresses"
        for ai in candidates {
            let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
            if fd < 0 { lastError = String(cString: strerror(errno)); continue }
            tune(fd)
            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            var r = Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen)
            if r < 0 && errno == EINPROGRESS {
                var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let pr = poll(&p, 1, Int32(timeout * 1000))
                if pr == 1 {
                    var err: Int32 = 0
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
                    if err == 0 { r = 0 } else { errno = err }
                } else if pr == 0 {
                    errno = ETIMEDOUT
                }
            }
            if r == 0 {
                _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
                return TCPSocket(fd: fd, remoteAddress: Net.string(from: ai.pointee.ai_addr) ?? host)
            }
            lastError = String(cString: strerror(errno))
            Darwin.close(fd)
        }
        throw FerryError.connectFailed("\(host):\(port) — \(lastError)")
    }
}

/// Listening TCP socket (IPv4, all interfaces).
public final class TCPListener: @unchecked Sendable {
    public let fd: Int32
    public let port: UInt16
    private let lock = NSLock()
    private var closed = false

    /// Binds `preferredPort`; if busy, falls back to an ephemeral port (when `fallback` is true).
    public init(preferredPort: UInt16, fallback: Bool = true, loopbackOnly: Bool = false) throws {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw FerryError.local("socket(): \(String(cString: strerror(errno)))") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        TCPSocket.tune(fd)
        func bindTo(_ port: UInt16) -> Bool {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = loopbackOnly ? INADDR_LOOPBACK.bigEndian : INADDR_ANY
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }
        if !bindTo(preferredPort) {
            let err = String(cString: strerror(errno))
            guard fallback, preferredPort != 0, bindTo(0) else {
                Darwin.close(fd)
                throw FerryError.local("cannot bind TCP port \(preferredPort): \(err)")
            }
        }
        guard Darwin.listen(fd, 16) == 0 else {
            let err = String(cString: strerror(errno))
            Darwin.close(fd)
            throw FerryError.local("listen(): \(err)")
        }
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        self.fd = fd
        self.port = UInt16(bigEndian: addr.sin_port)
    }

    deinit { close() }

    /// Blocks until a connection arrives. Returns nil once the listener is closed.
    public func accept() -> TCPSocket? {
        while true {
            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let c = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(fd, $0, &len) }
            }
            if c >= 0 {
                let remote = withUnsafePointer(to: &storage) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Net.string(from: $0) }
                } ?? "?"
                return TCPSocket(fd: c, remoteAddress: remote)
            }
            if errno == EINTR || errno == ECONNABORTED { continue }
            lock.lock(); let isClosed = closed; lock.unlock()
            if isClosed { return nil }
            if errno == EMFILE || errno == ENFILE { usleep(100_000); continue }
            return nil
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if closed { return }
        closed = true
        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}

public enum Net {
    /// "1.2.3.4" for IPv4 (incl. v4-mapped v6), bracket-less IPv6 otherwise.
    public static func string(from sa: UnsafePointer<sockaddr>) -> String? {
        switch Int32(sa.pointee.sa_family) {
        case AF_INET:
            return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                var a = sin.pointee.sin_addr
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &a, &buf, socklen_t(buf.count)) != nil else { return nil }
                return String(cString: buf)
            }
        case AF_INET6:
            return sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                var a = sin6.pointee.sin6_addr
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                guard inet_ntop(AF_INET6, &a, &buf, socklen_t(buf.count)) != nil else { return nil }
                let s = String(cString: buf)
                if s.hasPrefix("::ffff:"), s.contains(".") { return String(s.dropFirst(7)) }
                return s
            }
        default:
            return nil
        }
    }

    public struct Interface: Sendable, Equatable {
        public let name: String
        public let address: String
        public let broadcast: String?

        public init(name: String, address: String, broadcast: String?) {
            self.name = name
            self.address = address
            self.broadcast = broadcast
        }
    }

    /// Up, non-loopback IPv4 interfaces — every one of them (Wi-Fi, Ethernet, a phone's hotspot,
    /// USB tethering…), not just the primary one, and regardless of internet reachability.
    public static func ipv4Interfaces() -> [Interface] {
        var out: [Interface] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return out }
        defer { freeifaddrs(first) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let i = cur {
            defer { cur = i.pointee.ifa_next }
            let flags = Int32(i.pointee.ifa_flags)
            guard let sa = i.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_INET else { continue }
            let name = String(cString: i.pointee.ifa_name)
            guard let addr = string(from: sa) else { continue }
            var bcast: String?
            if flags & IFF_BROADCAST != 0, let b = i.pointee.ifa_dstaddr {
                bcast = string(from: b)
            }
            let mask = i.pointee.ifa_netmask.flatMap { string(from: $0) }
            if let iface = makeInterface(name: name, address: addr, netmask: mask, kernelBroadcast: bcast,
                                         flags: flags) {
                out.append(iface)
            }
        }
        return out
    }

    /// Pure part of `ipv4Interfaces` (unit-tested): filters and fills in the broadcast address.
    public static func makeInterface(name: String, address: String, netmask: String?, kernelBroadcast: String?,
                                     flags: Int32) -> Interface? {
        guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let ip = ipv4(address), ip != 0 else { return nil }
        var b: String?
        if flags & IFF_BROADCAST != 0 {
            // Prefer the kernel's broadcast address; derive it from the netmask if missing/bogus.
            if let kb = kernelBroadcast, let k = ipv4(kb), k != 0, k != ip { b = kb }
            else if let m = netmask { b = broadcastAddress(address, netmask: m) }
        }
        return Interface(name: name, address: address, broadcast: b)
    }

    /// Directed broadcast of `ip`/`netmask` ("192.168.43.17", "255.255.255.0" → "192.168.43.255").
    /// nil for invalid input or /31–/32 masks (no broadcast address).
    public static func broadcastAddress(_ ip: String, netmask: String) -> String? {
        guard let a = ipv4(ip), let m = ipv4(netmask) else { return nil }
        // Must be a contiguous mask (ones then zeros).
        let inv = ~m
        guard inv & (inv &+ 1) == 0, m != 0, inv > 1 else { return nil }
        return ipv4String(a | inv)
    }

    /// Where to send announces: the limited broadcast plus each interface's directed broadcast.
    public static func announceTargets(_ ifs: [Interface]) -> [String] {
        var targets = ["255.255.255.255"]
        for i in ifs {
            if let b = i.broadcast, !targets.contains(b) { targets.append(b) }
        }
        return targets
    }

    /// Interface name prefixes that never reach another device on the LAN: VPN / tunnels
    /// (utun, ipsec, ppp, gif, stf, tun, tap), Apple-internal links (awdl, llw, anpi) and
    /// VMware host-only networks (vmnet).
    static let nonLANPrefixes = ["utun", "ipsec", "ppp", "gif", "stf", "tun", "tap", "awdl", "llw", "anpi", "vmnet"]

    /// True if `iface` can carry Ferry traffic to another device: a Wi-Fi / Ethernet / hotspot /
    /// bridge link with a real (not self-assigned 169.254.x.x) IPv4 address. Internet reachability
    /// is irrelevant.
    public static func isLocalNetwork(_ iface: Interface) -> Bool {
        let n = iface.name.lowercased()
        if nonLANPrefixes.contains(where: { n.hasPrefix($0) }) { return false }
        guard let ip = ipv4(iface.address), ip != 0 else { return false }
        if ip >> 24 == 127 { return false }
        if ip >> 16 == 0xA9FE { return false }   // 169.254.0.0/16: no DHCP answer
        return true
    }

    /// "No usable local network" (PROTOCOL.md, Network-state guidance) is `!hasLocalNetwork(...)`.
    public static func hasLocalNetwork(_ ifs: [Interface]) -> Bool {
        ifs.contains(where: isLocalNetwork)
    }

    /// Host-order IPv4 value of a dotted quad.
    public static func ipv4(_ s: String) -> UInt32? {
        var a = in_addr()
        guard inet_pton(AF_INET, s, &a) == 1 else { return nil }
        return UInt32(bigEndian: a.s_addr)
    }

    public static func ipv4String(_ v: UInt32) -> String {
        "\(v >> 24).\((v >> 16) & 0xff).\((v >> 8) & 0xff).\(v & 0xff)"
    }

    /// Splits "host", "host:port", "[v6]:port" → (host, port).
    public static func parseHostPort(_ s: String, defaultPort: UInt16 = FerryProtocol.tcpPort) -> (String, UInt16)? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if t.hasPrefix("[") {
            guard let close = t.firstIndex(of: "]") else { return nil }
            let host = String(t[t.index(after: t.startIndex)..<close])
            let rest = t[t.index(after: close)...]
            if rest.isEmpty { return (host, defaultPort) }
            guard rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()) else { return nil }
            return (host, p)
        }
        let parts = t.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2 {
            guard let p = UInt16(parts[1]), !parts[0].isEmpty else { return nil }
            return (String(parts[0]), p)
        }
        return (t, defaultPort)
    }
}
