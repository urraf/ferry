import Darwin
import Foundation
import UniformTypeIdentifiers

/// Sends offers (files or text) to a receiver. All `send…` calls block; run them on a background thread.
public enum TransferClient {
    public struct Item: Sendable {
        public let wireName: String
        public let url: URL
        public let size: Int64
        /// Last-modified time in ms (0 if unknown); part of the v1.1 transferId.
        public let mtimeMillis: Int64

        public init(wireName: String, url: URL, size: Int64, mtimeMillis: Int64 = 0) {
            self.wireName = wireName
            self.url = url
            self.size = size
            self.mtimeMillis = mtimeMillis
        }
    }

    /// Options of a file send.
    public struct SendOptions: Sendable {
        /// Parallel data connections wanted (the receiver's `streams` and 4 also cap it).
        public var streams = FerryV11.senderMaxStreams
        /// Offer the v1.1 flow (resume + multistream). False = plain v1 offer.
        public var useV11 = true
        public var chunkSize = FerryV11.defaultChunkSize
        /// Retry network failures every 3 s for up to 2 min (then the session ends `.paused`).
        public var autoReconnect = true
        public var reconnectInterval = FerryV11.reconnectInterval
        public var reconnectWindow = FerryV11.reconnectWindow
        /// Looks the peer up again before each retry (its IP may have changed).
        public var resolveTarget: (@Sendable () -> (String, UInt16)?)?
        /// Testing: drop all connections once this many payload bytes were sent (first attempt only).
        public var failAfterBytes: Int64?

        public init() {}
    }

    /// Expands files and folders into wire items. Folders recurse under their own name
    /// (`Photos/IMG_001.jpg`); `.DS_Store` files are skipped.
    public static func collect(_ urls: [URL]) throws -> [Item] {
        var items: [Item] = []
        let fm = FileManager.default
        func millis(_ attrs: [FileAttributeKey: Any]) -> Int64 {
            guard let d = attrs[.modificationDate] as? Date else { return 0 }
            let ms = (d.timeIntervalSince1970 * 1000).rounded(.down)
            return ms.isFinite && ms >= 0 && ms < 9e15 ? Int64(ms) : 0
        }
        for original in urls {
            let url = original.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                throw FerryError.local("\(original.lastPathComponent) no longer exists.")
            }
            if isDir.boolValue {
                let base = url.lastPathComponent.isEmpty ? "folder" : url.lastPathComponent
                guard let e = fm.enumerator(atPath: url.path) else { continue }
                var found: [(String, Int64, Int64)] = []
                while let rel = e.nextObject() as? String {
                    guard let attrs = e.fileAttributes, (attrs[.type] as? FileAttributeType) == .typeRegular else { continue }
                    if (rel as NSString).lastPathComponent == ".DS_Store" { continue }
                    found.append((rel, (attrs[.size] as? NSNumber)?.int64Value ?? 0, millis(attrs)))
                }
                found.sort { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
                for (rel, size, m) in found {
                    items.append(Item(wireName: base + "/" + rel, url: url.appendingPathComponent(rel), size: size,
                                      mtimeMillis: m))
                }
            } else {
                let attrs = try fm.attributesOfItem(atPath: url.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                items.append(Item(wireName: original.lastPathComponent, url: url, size: size, mtimeMillis: millis(attrs)))
            }
        }
        return items
    }

    public static func mimeType(for name: String) -> String? {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return nil }
        return UTType(filenameExtension: ext)?.preferredMIMEType
    }

    public static func makeSession(items: [Item], peerName: String) -> TransferSession {
        TransferSession(direction: .send, peerName: peerName, fileCount: items.count,
                        totalBytes: items.reduce(0) { $0 + $1.size })
    }

    /// The OFFER for these items (with v1.1 fields unless `useV11` is false).
    public static func makeOffer(_ items: [Item], identity: LocalIdentity, useV11: Bool = true,
                                 chunkSize: Int64 = FerryV11.defaultChunkSize) -> Offer {
        var offer = Offer(senderId: identity.id, senderName: identity.name, platform: identity.platform,
                          files: items.map { FileEntry(name: $0.wireName, size: $0.size, mime: mimeType(for: $0.wireName)) },
                          text: nil)
        if useV11 {
            offer.caps = FerryV11.caps
            offer.chunkSize = chunkSize
            offer.transferId = FerryV11.transferId(senderId: identity.id,
                                                   files: items.map { ($0.wireName, $0.size, $0.mtimeMillis) })
        }
        // `mime` is optional; drop it if that is what it takes to fit the 1 MiB frame limit.
        if !fitsInFrame(offer) {
            offer.files = offer.files.map { FileEntry(name: $0.name, size: $0.size, mime: nil) }
        }
        return offer
    }

    /// Sends files. Throws on failure, decline or cancellation; the session's final state is set either way.
    /// Network failures are retried (see `SendOptions`); after giving up the session ends `.paused`
    /// and `FerryError.paused` is thrown.
    public static func sendFiles(_ items: [Item], host: String, port: UInt16, identity: LocalIdentity,
                                 session: TransferSession, options: SendOptions = SendOptions()) throws {
        let offer = makeOffer(items, identity: identity, useV11: options.useV11, chunkSize: options.chunkSize)
        var target = (host, port)
        var firstFailure: Date?
        var attempt = 0
        var lastWire: Int64 = 0
        var peerIsV1 = false
        var everConnected = false
        while true {
            attempt += 1
            var ctx = AttemptContext(failAfter: attempt == 1 ? options.failAfterBytes : nil)
            do {
                if session.isCancelled { throw FerryError.cancelled }
                guard fitsInFrame(offer) else { throw FerryError.offerTooLarge(files: offer.files.count) }
                try attemptFiles(offer: offer, items: items, host: target.0, port: target.1, session: session,
                                 options: options, ctx: &ctx)
                session.setState(.done)
                return
            } catch {
                var fe = (error as? FerryError) ?? .io(error.localizedDescription)
                if session.isCancelled { fe = .cancelled }
                if ctx.peerIsV1 { peerIsV1 = true }
                if ctx.connected { everConnected = true }
                // `busy` while reconnecting = the receiver still holds our old session: retry.
                let busyRetry: Bool = { if case .rejected("busy") = fe { return attempt > 1 }; return false }()
                switch fe {
                case .cancelled:
                    session.setState(.cancelled)
                    throw fe
                case .rejected(let r) where !busyRetry:
                    session.setState(.declined(r)) // no-op if already set
                    throw fe
                default: break
                }
                // Reconnect only after the first attempt actually connected (a wrong IP fails at once),
                // and never for a plain v1 receiver mid-stream (it cannot resume; re-offering restarts from zero).
                let retryable = options.autoReconnect && everConnected && (isNetworkError(fe) || busyRetry)
                    && !(peerIsV1 && ctx.streamedV1)
                if !retryable {
                    session.setState(.failed(fe.localizedDescription))
                    throw fe
                }
                let wire = session.snapshot().wireBytes
                if wire > lastWire { firstFailure = nil; lastWire = wire } // progress → restart the 2-min window
                let start = firstFailure ?? Date()
                firstFailure = start
                if Date().timeIntervalSince(start) >= options.reconnectWindow {
                    session.setState(.paused(fe.localizedDescription))
                    throw FerryError.paused(fe.localizedDescription)
                }
                session.setState(.reconnecting(fe.localizedDescription))
                // Sleep (cancellable), then look the peer up again by id.
                let until = Date().addingTimeInterval(options.reconnectInterval)
                while Date() < until && !session.isCancelled { usleep(100_000) }
                if session.isCancelled { session.setState(.cancelled); throw FerryError.cancelled }
                if let t = options.resolveTarget?() { target = t }
            }
        }
    }

    static func isNetworkError(_ e: FerryError) -> Bool {
        switch e {
        case .connectFailed, .closed, .timedOut, .io: return true
        case .remoteFailed(let r): return r == "incomplete"
        default: return false
        }
    }

    /// Sends a text/link share.
    public static func sendText(_ text: String, host: String, port: UInt16, identity: LocalIdentity,
                                session: TransferSession) throws {
        let offer = Offer(senderId: identity.id, senderName: identity.name, platform: identity.platform,
                          files: [], text: text)
        do {
            if session.isCancelled { throw FerryError.cancelled }
            guard fitsInFrame(offer) else { throw FerryError.offerTooLarge(files: 0) }
            let (conn, _) = try openAndOffer(offer, host: host, port: port, session: session)
            defer { conn.close() }
            try readDone(conn, session: session)
            session.setState(.done)
        } catch {
            var fe = (error as? FerryError) ?? .io(error.localizedDescription)
            if session.isCancelled { fe = .cancelled }
            switch fe {
            case .cancelled: session.setState(.cancelled)
            case .rejected(let r): session.setState(.declined(r))
            default: session.setState(.failed(fe.localizedDescription))
            }
            throw fe
        }
    }

    /// True if the OFFER frame stays within the protocol's 1 MiB limit.
    public static func fitsInFrame(_ offer: Offer) -> Bool {
        guard let body = try? JSON.encode(offer.json()) else { return false }
        return body.count <= FerryProtocol.maxFrame
    }

    // MARK: - One attempt

    struct AttemptContext {
        var failAfter: Int64?
        var peerIsV1 = false
        var streamedV1 = false
        var connected = false
    }

    /// Connects, sends the OFFER and returns the accepted RESPONSE. Throws `.rejected` on decline.
    private static func openAndOffer(_ offer: Offer, host: String, port: UInt16, session: TransferSession,
                                     connected: UnsafeMutablePointer<Bool>? = nil) throws -> (TCPSocket, [String: Any]) {
        session.setState(.connecting)
        let conn = try TCPSocket.connect(host: host, port: port, timeout: 8)
        connected?.pointee = true
        do {
            session.attach(conn)
            conn.setTimeouts(receive: FerryProtocol.decisionTimeout + 15, send: 60)
            var hdr = FerryProtocol.magic
            hdr.append(FerryProtocol.version)
            try conn.writeAll(Data(hdr))
            try conn.writeFrame(offer.json())
            session.setState(.waitingForAcceptance)
            let resp = try conn.readFrame()
            guard (resp["type"] as? String) == "response" else { throw FerryError.badFrame("expected response") }
            guard (resp["accepted"] as? Bool) == true else {
                let reason = (resp["reason"] as? String) ?? "declined"
                // (`busy` may be retried by the reconnect loop, which sets the final state itself.)
                if reason != "busy" { session.setState(.declined(reason)) }
                throw FerryError.rejected(reason)
            }
            return (conn, resp)
        } catch {
            conn.close()
            throw error
        }
    }

    private static func readDone(_ conn: TCPSocket, session: TransferSession) throws {
        session.setState(.finishing)
        conn.setTimeouts(receive: 600)
        let done = try conn.readFrame()
        guard (done["type"] as? String) == "done" else { throw FerryError.badFrame("expected done") }
        guard (done["ok"] as? Bool) == true else {
            throw FerryError.remoteFailed((done["reason"] as? String) ?? "unknown error")
        }
    }

    private static func attemptFiles(offer: Offer, items: [Item], host: String, port: UInt16,
                                     session: TransferSession, options: SendOptions,
                                     ctx: inout AttemptContext) throws {
        var connected = false
        let opened: (TCPSocket, [String: Any])
        do {
            opened = try withUnsafeMutablePointer(to: &connected) {
                try openAndOffer(offer, host: host, port: port, session: session, connected: $0)
            }
            ctx.connected = connected
        } catch {
            ctx.connected = connected
            throw error
        }
        let (conn, resp) = opened
        defer { conn.close() }
        let caps = FerryV11.parseCaps(resp["caps"])
        if offer.wantsMultistream, caps.contains(FerryV11.capMultistream),
           let token = resp["session"] as? String, FerryV11.isValidToken(token) {
            let streams = Int(min(8, max(1, jsonInt64(resp["streams"]) ?? 1)))
            try multistream(offer: offer, items: items, control: conn, host: host, port: port, token: token,
                            streams: min(streams, options.streams, FerryV11.senderMaxStreams),
                            have: resp["have"], session: session, failAfter: ctx.failAfter)
            return
        }
        // Plain v1: sequential stream on this connection.
        ctx.peerIsV1 = true
        session.setInitialBytes(0, resumed: false, streams: 1)
        session.setState(.transferring)
        ctx.streamedV1 = true
        do {
            try streamV1(items, to: conn, session: session)
        } catch {
            // The receiver may have explained why it hung up (e.g. disk full).
            if !session.isCancelled {
                conn.setTimeouts(receive: 2)
                if let f = try? conn.readFrame(), (f["type"] as? String) == "done", (f["ok"] as? Bool) != true {
                    throw FerryError.remoteFailed((f["reason"] as? String) ?? "unknown error")
                }
            }
            throw error
        }
        try readDone(conn, session: session)
    }

    private static func streamV1(_ items: [Item], to conn: TCPSocket, session: TransferSession) throws {
        let bufSize = FerryProtocol.ioBufferSize
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        defer { buf.deallocate() }
        for item in items {
            session.setCurrentFile((item.wireName as NSString).lastPathComponent)
            if item.size == 0 { continue }
            let fd = open(item.url.path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else {
                throw FerryError.local("Cannot read \(item.url.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            defer { close(fd) }
            _ = fcntl(fd, F_RDAHEAD, 1)
            var left = item.size
            while left > 0 {
                let want = Int(min(Int64(bufSize), left))
                let n = read(fd, buf, want)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FerryError.local("Read failed for \(item.url.lastPathComponent): \(String(cString: strerror(errno)))")
                }
                if n == 0 { throw FerryError.local("\(item.url.lastPathComponent) shrank while sending.") }
                try conn.writeAll(buf, n)
                left -= Int64(n)
                session.add(n)
            }
        }
    }

    // MARK: - v1.1 multistream

    /// Shared work queue of missing chunks (file order, then chunk order) + attempt-wide abort.
    final class ChunkQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var ranges: [(file: Int, chunks: Range<Int64>)]
        private var ri = 0
        private var next: Int64 = 0
        private var error: FerryError?
        private var sockets: [TCPSocket] = []
        private var wire: Int64 = 0
        private let failAfter: Int64?

        init(ranges: [(file: Int, chunks: Range<Int64>)], failAfter: Int64?) {
            self.ranges = ranges
            self.failAfter = failAfter
            next = ranges.first?.chunks.lowerBound ?? 0
        }

        func take() -> (file: Int, chunk: Int64)? {
            lock.lock(); defer { lock.unlock() }
            if error != nil { return nil }
            while ri < ranges.count {
                let r = ranges[ri]
                if next < r.chunks.upperBound {
                    let c = next
                    next += 1
                    return (r.file, c)
                }
                ri += 1
                if ri < ranges.count { next = ranges[ri].chunks.lowerBound }
            }
            return nil
        }

        func register(_ s: TCPSocket) {
            lock.lock()
            sockets.append(s)
            let failed = error != nil
            lock.unlock()
            if failed { s.cancel() }
        }

        /// Records the first error and aborts every connection of this attempt.
        func fail(_ e: FerryError) {
            lock.lock()
            if error == nil { error = e }
            let s = sockets
            lock.unlock()
            for x in s { x.cancel() }
        }

        var firstError: FerryError? { lock.lock(); defer { lock.unlock() }; return error }

        /// Counts payload bytes; returns false once the simulated drop (`failAfter`) is reached.
        func addWire(_ n: Int) -> Bool {
            lock.lock(); defer { lock.unlock() }
            wire += Int64(n)
            if let f = failAfter, wire >= f { return false }
            return true
        }
    }

    /// Missing chunk ranges given the receiver's `have` (untrusted JSON; invalid entries ignored).
    static func plan(files: [FileEntry], chunkSize: Int64, have: Any?) -> (ranges: [(file: Int, chunks: Range<Int64>)], haveBytes: Int64, missing: Int64) {
        var sets = files.map { ChunkSet(count: Int(FerryV11.chunkCount(size: $0.size, chunkSize: chunkSize) ?? 0)) }
        if let arr = have as? [Any] {
            for e in arr {
                guard let d = e as? [String: Any], let i = jsonInt64(d["index"]), i < Int64(files.count) else { continue }
                sets[Int(i)].insert(rangesJSON: d["ranges"])
            }
        }
        var out: [(file: Int, chunks: Range<Int64>)] = []
        var missing: Int64 = 0
        for (i, s) in sets.enumerated() {
            var cursor = 0
            for r in s.ranges {
                if r.lowerBound > cursor { out.append((i, Int64(cursor)..<Int64(r.lowerBound))) }
                cursor = r.upperBound
            }
            if cursor < s.count { out.append((i, Int64(cursor)..<Int64(s.count))) }
        }
        for r in out { missing += r.chunks.upperBound - r.chunks.lowerBound }
        return (out, MultiReceive.bytes(of: sets, files: files, chunkSize: chunkSize), missing)
    }

    private static func multistream(offer: Offer, items: [Item], control: TCPSocket, host: String, port: UInt16,
                                     token: String, streams: Int, have: Any?, session: TransferSession,
                                     failAfter: Int64?) throws {
        let cs = offer.chunkSize ?? FerryV11.defaultChunkSize
        let p = plan(files: offer.files, chunkSize: cs, have: have)
        let n = p.missing == 0 ? 0 : Int(min(Int64(max(1, streams)), p.missing))
        session.setInitialBytes(p.haveBytes, resumed: p.haveBytes > 0, streams: max(1, n))
        session.setState(.transferring)
        let queue = ChunkQueue(ranges: p.ranges, failAfter: failAfter)
        queue.register(control)

        // The control connection is idle until DONE; one watcher thread is its only reader.
        // Anything arriving before we send `complete` (e.g. done ok:false = disk full) aborts the data connections.
        let box = FrameBox()
        control.setTimeouts(receive: nil, send: 30)
        let watcherExited = DispatchSemaphore(value: 0)
        let watcher = Thread {
            defer { watcherExited.signal() }
            while !box.stopped {
                if control.waitReadable(timeout: 0.25) {
                    if box.stopped { return } // never touch the fd once the attempt is over
                    let r: Result<[String: Any], FerryError>
                    do { r = .success(try control.readFrame()) } catch {
                        r = .failure((error as? FerryError) ?? .io(error.localizedDescription))
                    }
                    box.set(r)
                    if !box.completeSent {
                        if case .success(let f) = r, (f["type"] as? String) == "done", (f["ok"] as? Bool) != true {
                            queue.fail(.remoteFailed((f["reason"] as? String) ?? "unknown error"))
                        } else {
                            queue.fail(.closed)
                        }
                    }
                    return
                }
            }
        }
        watcher.name = "ferry.control"
        watcher.start()
        // Join the watcher before the caller closes the control socket (no use of a closed/reused fd).
        defer {
            box.stop()
            if watcherExited.wait(timeout: .now() + 1) == .timedOut {
                control.cancel() // unblocks a read stuck on a half-received frame
                watcherExited.wait()
            }
        }

        let group = DispatchGroup()
        for k in 0..<n {
            group.enter()
            let t = Thread {
                defer { group.leave() }
                do {
                    try dataWorker(items: items, offer: offer, host: host, port: port, token: token,
                                   chunkSize: cs, queue: queue, session: session)
                } catch {
                    queue.fail((error as? FerryError) ?? .io(error.localizedDescription))
                }
            }
            t.name = "ferry.data.\(k)"
            t.qualityOfService = .userInitiated
            t.stackSize = 1 << 20
            t.start()
        }
        group.wait()
        if session.isCancelled { throw FerryError.cancelled }
        if let e = queue.firstError {
            // Prefer the receiver's own explanation if it sent one.
            if case .success(let f)? = box.wait(timeout: 0.5), (f["type"] as? String) == "done", (f["ok"] as? Bool) != true {
                throw FerryError.remoteFailed((f["reason"] as? String) ?? "unknown error")
            }
            throw e
        }
        box.markCompleteSent()
        session.setState(.finishing)
        try control.writeFrame(["type": "complete"])
        guard let r = box.wait(timeout: 600) else { throw FerryError.timedOut }
        let done = try r.get()
        guard (done["type"] as? String) == "done" else { throw FerryError.badFrame("expected done") }
        guard (done["ok"] as? Bool) == true else {
            throw FerryError.remoteFailed((done["reason"] as? String) ?? "unknown error")
        }
    }

    /// One data connection: join, then pull chunks from the shared queue until it is empty.
    private static func dataWorker(items: [Item], offer: Offer, host: String, port: UInt16, token: String,
                                   chunkSize: Int64, queue: ChunkQueue, session: TransferSession) throws {
        guard queue.firstError == nil else { return }
        let conn = try TCPSocket.connect(host: host, port: port, timeout: 8)
        defer { conn.close(); session.detach(conn) }
        queue.register(conn)
        session.attach(conn)
        conn.setTimeouts(receive: 30, send: 60)
        var hdr = FerryProtocol.magic
        hdr.append(FerryProtocol.version)
        try conn.writeAll(Data(hdr))
        try conn.writeFrame(["type": "join", "session": token])

        let bufSize = Int(min(chunkSize, Int64(FerryProtocol.ioBufferSize * 4)))
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        defer { buf.deallocate() }
        var openFile: (index: Int, fd: Int32)?
        defer { if let f = openFile { close(f.fd) } }

        while case let (fi, chunk)? = queue.take() {
            if session.isCancelled { throw FerryError.cancelled }
            let item = items[fi]
            guard let len = FerryV11.chunkLength(size: item.size, chunkSize: chunkSize, chunk: chunk) else { continue }
            if openFile?.index != fi {
                if let f = openFile { close(f.fd); openFile = nil }
                let fd = open(item.url.path, O_RDONLY | O_CLOEXEC)
                guard fd >= 0 else {
                    throw FerryError.local("Cannot read \(item.url.lastPathComponent): \(String(cString: strerror(errno)))")
                }
                openFile = (fi, fd)
                session.setCurrentFile((item.wireName as NSString).lastPathComponent)
            }
            let fd = openFile!.fd
            try conn.writeFrame(["type": "chunk", "index": fi, "chunk": chunk, "length": len])
            var sent: Int64 = 0
            let base = chunk * chunkSize
            while sent < len {
                let want = Int(min(Int64(bufSize), len - sent))
                let r = pread(fd, buf, want, off_t(base + sent))
                if r < 0 {
                    if errno == EINTR { continue }
                    throw FerryError.local("Read failed for \(item.url.lastPathComponent): \(String(cString: strerror(errno)))")
                }
                if r == 0 { throw FerryError.local("\(item.url.lastPathComponent) changed while sending.") }
                try conn.writeAll(buf, r)
                sent += Int64(r)
                session.add(r)
                if !queue.addWire(r) {
                    // --fail-after: simulate the network dropping every connection at once.
                    queue.fail(.closed)
                    throw FerryError.closed
                }
            }
        }
        if let e = queue.firstError { throw e }
        try conn.writeFrame(["type": "end"])
        // Half-close and wait for the receiver to close: it has then written every chunk we sent,
        // so `complete` on the control connection can never overtake our data.
        conn.shutdownWrite()
        conn.waitForPeerClose(timeout: 30)
    }
}

/// One-shot result slot for the control-connection watcher.
final class FrameBox: @unchecked Sendable {
    private let cond = NSCondition()
    private var value: Result<[String: Any], FerryError>?
    private var _stopped = false
    private var _completeSent = false

    var stopped: Bool { cond.lock(); defer { cond.unlock() }; return _stopped }
    var completeSent: Bool { cond.lock(); defer { cond.unlock() }; return _completeSent }

    func stop() { cond.lock(); _stopped = true; cond.broadcast(); cond.unlock() }
    func markCompleteSent() { cond.lock(); _completeSent = true; cond.unlock() }

    func set(_ r: Result<[String: Any], FerryError>) {
        cond.lock()
        if value == nil { value = r }
        cond.broadcast()
        cond.unlock()
    }

    func wait(timeout: TimeInterval) -> Result<[String: Any], FerryError>? {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock(); defer { cond.unlock() }
        while value == nil && Date() < deadline { _ = cond.wait(until: deadline) }
        return value
    }
}
