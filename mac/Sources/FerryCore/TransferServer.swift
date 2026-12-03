import Darwin
import Foundation

/// An offer that arrived on the TCP listener and awaits a decision.
public struct IncomingOffer: Sendable, Identifiable {
    public let id = UUID()
    public let offer: Offer
    public let remoteAddress: String
    public let receivedAt = Date()
    /// v1.1: this offer continues a transfer the user already accepted earlier (auto-accept it,
    /// show "Resuming…"). `resumeBytes` are already on disk.
    public internal(set) var isResume = false
    public internal(set) var resumeBytes: Int64 = 0
    /// v1.1 flow will be used if accepted (resumable: partial data is kept on failure).
    public internal(set) var isResumable = false
}

public enum OfferDecision: Sendable {
    case accept
    case decline(ResponseReason)
}

/// All delegate methods are called on background threads.
public protocol TransferServerDelegate: AnyObject {
    /// Call `decide` exactly once, from any thread. If it is not called within
    /// 120 s the server answers `timeout` and reports `offerWithdrawn`.
    func transferServer(_ server: TransferServer, didReceive offer: IncomingOffer,
                        decide: @escaping @Sendable (OfferDecision) -> Void)
    /// The sender hung up (or the decision timed out) before a decision was made.
    func transferServer(_ server: TransferServer, offerWithdrawn offer: IncomingOffer, timedOut: Bool)
    /// A file offer was accepted; bytes are about to flow.
    func transferServer(_ server: TransferServer, didStart session: TransferSession, for offer: IncomingOffer)
    func transferServer(_ server: TransferServer, didReceiveText text: String, from offer: IncomingOffer)
    /// `items` are the top-level files/folders that were created.
    func transferServer(_ server: TransferServer, session: TransferSession, for offer: IncomingOffer,
                        didFinish result: Result<[URL], FerryError>)
    /// Where to store files of this offer.
    func downloadDirectory(for server: TransferServer) -> URL
}

/// Accepts Ferry connections and receives files on dedicated threads.
public final class TransferServer: @unchecked Sendable {
    public weak var delegate: TransferServerDelegate?
    public private(set) var port: UInt16 = 0
    /// If false, a second concurrent offer is answered with `busy`.
    public var allowsConcurrentTransfers = true
    /// Answer v1.1 offers with the v1.1 flow (resume + multistream). False = behave like a v1 receiver.
    public var enableV11 = true
    let registry = SessionRegistry()

    private var listener: TCPListener?
    private let lock = NSLock()
    private var active = 0

    public init() {}

    /// Binds the preferred port (falling back to an ephemeral one) and starts accepting.
    @discardableResult
    public func start(preferredPort: UInt16 = FerryProtocol.tcpPort, loopbackOnly: Bool = false) throws -> UInt16 {
        let l = try TCPListener(preferredPort: preferredPort, fallback: true, loopbackOnly: loopbackOnly)
        listener = l
        port = l.port
        let t = Thread { [weak self] in
            while let conn = l.accept() {
                let h = Thread { self?.handle(conn) }
                h.name = "ferry.receive"
                h.qualityOfService = .userInitiated
                h.start()
            }
        }
        t.name = "ferry.accept"
        t.start()
        return l.port
    }

    public func stop() {
        listener?.close()
        listener = nil
    }

    // MARK: - Connection handling

    private func handle(_ conn: TCPSocket) {
        defer { conn.close() }
        conn.setTimeouts(receive: 30, send: 60)
        let hdr: Data
        do { hdr = try conn.readExact(5) } catch { return }
        guard Array(hdr.prefix(4)) == FerryProtocol.magic, hdr[hdr.startIndex + 4] == FerryProtocol.version else {
            try? conn.writeFrame(["type": "response", "accepted": false, "reason": ResponseReason.version.rawValue])
            return
        }
        let first: [String: Any]
        do { first = try conn.readFrame() } catch {
            try? conn.writeFrame(["type": "response", "accepted": false, "reason": ResponseReason.error.rawValue])
            return
        }
        if (first["type"] as? String) == "join" {
            handleJoin(conn, first)
            return
        }
        guard let offer = Offer.parse(first) else {
            try? conn.writeFrame(["type": "response", "accepted": false, "reason": ResponseReason.error.rawValue])
            return
        }
        guard let delegate else { return }

        lock.lock()
        let busy = !allowsConcurrentTransfers && active > 0
        if !busy { active += 1 }
        lock.unlock()
        if busy {
            try? conn.writeFrame(["type": "response", "accepted": false, "reason": ResponseReason.busy.rawValue])
            return
        }
        defer { lock.lock(); active -= 1; lock.unlock() }

        var incoming = IncomingOffer(offer: offer, remoteAddress: conn.remoteAddress)
        // v1.1 eligibility (sizes/chunk counts are attacker-controlled: bound them first).
        var dir: URL? = nil
        var useV11 = false
        if !offer.isText {
            dir = delegate.downloadDirectory(for: self)
            if enableV11, offer.wantsMultistream, let cs = offer.chunkSize, let tid = offer.transferId,
               let n = FerryV11.totalChunks(offer.files, chunkSize: cs), n <= FerryV11.maxTotalChunks,
               registry.sessions(transferId: tid).allSatisfy({ $0.offer.senderId == offer.senderId }) {
                useV11 = true
                incoming.isResumable = true
                if let prev = MultiReceive.existing(for: offer, root: dir!), prev.accepted {
                    incoming.isResume = true
                    incoming.resumeBytes = MultiReceive.bytes(of: prev, files: offer.files)
                }
            }
        }
        let box = DecisionBox()
        delegate.transferServer(self, didReceive: incoming) { box.set($0) }

        // Wait for the human (or auto-accept), watching for the sender hanging up.
        let deadline = Date().addingTimeInterval(FerryProtocol.decisionTimeout)
        var decision: OfferDecision?
        while decision == nil {
            decision = box.wait(timeout: 0.25)
            if decision != nil { break }
            if conn.peerHasClosed() {
                box.set(.decline(.error)) // later decide() calls are ignored
                delegate.transferServer(self, offerWithdrawn: incoming, timedOut: false)
                return
            }
            if Date() >= deadline {
                box.set(.decline(.timeout))
                decision = box.wait(timeout: 0)
                if case .decline(.timeout)? = decision {
                    delegate.transferServer(self, offerWithdrawn: incoming, timedOut: true)
                }
            }
        }

        guard case .accept? = decision else {
            var reason = ResponseReason.declined
            if case .decline(let r)? = decision { reason = r }
            try? conn.writeFrame(["type": "response", "accepted": false, "reason": reason.rawValue])
            return
        }
        // Make sure we can actually store the files before telling the sender to stream
        // (this also surfaces macOS's Downloads-folder permission prompt before any bytes flow).
        if let dir {
            do {
                try Self.prepareDownloadDirectory(dir)
            } catch {
                try? conn.writeFrame(["type": "response", "accepted": false, "reason": ResponseReason.error.rawValue])
                let fe = (error as? FerryError) ?? .local(error.localizedDescription)
                let session = TransferSession(direction: .receive, peerName: offer.senderName,
                                              fileCount: offer.files.count, totalBytes: offer.totalSize)
                session.setState(.failed(fe.localizedDescription))
                delegate.transferServer(self, didStart: session, for: incoming)
                delegate.transferServer(self, session: session, for: incoming, didFinish: .failure(fe))
                return
            }
        }
        if useV11, let dir {
            runV11(conn, incoming: incoming, dir: dir, delegate: delegate)
            return
        }
        do {
            try conn.writeFrame(["type": "response", "accepted": true])
        } catch {
            delegate.transferServer(self, offerWithdrawn: incoming, timedOut: false)
            return
        }

        if offer.isText {
            delegate.transferServer(self, didReceiveText: offer.text ?? "", from: incoming)
            try? conn.writeFrame(["type": "done", "ok": true])
            return
        }

        let session = TransferSession(direction: .receive, peerName: offer.senderName,
                                      fileCount: offer.files.count, totalBytes: offer.totalSize)
        session.attach(conn)
        delegate.transferServer(self, didStart: session, for: incoming)
        do {
            let items = try receiveFiles(offer.files, from: conn, into: dir!, session: session,
                                         senderName: offer.senderName)
            session.setState(.finishing)
            try conn.writeFrame(["type": "done", "ok": true])
            session.setState(.done)
            delegate.transferServer(self, session: session, for: incoming, didFinish: .success(items))
        } catch {
            let fe = (error as? FerryError) ?? .io(error.localizedDescription)
            if session.isCancelled {
                session.setState(.cancelled)
            } else {
                try? conn.writeFrame(["type": "done", "ok": false, "reason": fe.localizedDescription])
                session.setState(.failed(fe.localizedDescription))
            }
            delegate.transferServer(self, session: session, for: incoming,
                                    didFinish: .failure(session.isCancelled ? .cancelled : fe))
        }
    }

    // MARK: - v1.1 (resume + multistream)

    private func handleJoin(_ conn: TCPSocket, _ frame: [String: Any]) {
        // Unknown or expired session → just close the connection.
        guard let token = frame["session"] as? String, FerryV11.isValidToken(token),
              let mr = registry.find(token), !mr.hasEnded else { return }
        mr.serveData(conn)
    }

    private func runV11(_ conn: TCPSocket, incoming: IncomingOffer, dir: URL, delegate: TransferServerDelegate) {
        let offer = incoming.offer
        let session = TransferSession(direction: .receive, peerName: offer.senderName,
                                      fileCount: offer.files.count, totalBytes: offer.totalSize)
        func failEarly(_ e: FerryError) {
            try? conn.writeFrame(["type": "response", "accepted": false, "reason": ResponseReason.error.rawValue])
            session.setState(.failed(e.localizedDescription))
            delegate.transferServer(self, didStart: session, for: incoming)
            delegate.transferServer(self, session: session, for: incoming, didFinish: .failure(e))
        }
        // A reconnecting sender may arrive before we noticed its old control connection died.
        for old in registry.sessions(transferId: offer.transferId ?? "") { old.supersede() }
        let mr: MultiReceive
        do {
            mr = try MultiReceive(offer: offer, root: dir, session: session,
                                  previous: MultiReceive.existing(for: offer, root: dir))
        } catch {
            failEarly((error as? FerryError) ?? .local(error.localizedDescription))
            return
        }
        registry.add(mr)
        defer { registry.remove(mr) }
        do {
            try conn.writeFrame(["type": "response", "accepted": true, "caps": FerryV11.caps,
                                 "session": mr.token, "streams": FerryV11.receiverStreams, "have": mr.have])
        } catch {
            mr.abortKeepingPartial()
            delegate.transferServer(self, offerWithdrawn: incoming, timedOut: false)
            return
        }
        session.attach(conn)
        session.setInitialBytes(mr.haveBytes, resumed: mr.isResume, streams: FerryV11.receiverStreams)
        delegate.transferServer(self, didStart: session, for: incoming)
        session.setState(.transferring)
        conn.setTimeouts(receive: 30, send: 30)

        func finish(_ r: Result<[URL], FerryError>) {
            delegate.transferServer(self, session: session, for: incoming, didFinish: r)
        }
        func lost(_ why: String) {
            mr.abortKeepingPartial()
            let e = FerryError.io(why)
            session.setState(.failed(why))
            finish(.failure(e))
        }
        let lostMessage = "Connection lost. Received data is kept — it resumes when \(offer.senderName) sends again."
        while true {
            if session.isCancelled {
                mr.abortDiscarding()
                session.setState(.cancelled)
                finish(.failure(.cancelled))
                return
            }
            if mr.superseded {
                lost("Reconnected — continuing in a new transfer.")
                return
            }
            if let f = mr.currentFailure {
                try? conn.writeFrame(["type": "done", "ok": false, "reason": f.localizedDescription])
                mr.abortKeepingPartial()
                session.setState(.failed(f.localizedDescription))
                finish(.failure(f))
                return
            }
            if conn.waitReadable(timeout: 1) {
                let frame: [String: Any]
                do { frame = try conn.readFrame() } catch {
                    if session.isCancelled { continue }
                    lost(lostMessage)
                    return
                }
                guard (frame["type"] as? String) == "complete" else { continue } // ignore unknown frames
                let all = mr.waitForAllChunks()
                if session.isCancelled { continue }
                guard all else {
                    try? conn.writeFrame(["type": "done", "ok": false, "reason": "incomplete"])
                    lost("Some parts are missing; waiting for \(offer.senderName) to resend them.")
                    return
                }
                session.setState(.finishing)
                do {
                    let items = try mr.finalize(senderName: offer.senderName)
                    try? conn.writeFrame(["type": "done", "ok": true])
                    session.setState(.done)
                    finish(.success(items))
                } catch {
                    let fe = (error as? FerryError) ?? .local(error.localizedDescription)
                    try? conn.writeFrame(["type": "done", "ok": false, "reason": fe.localizedDescription])
                    session.setState(.failed(fe.localizedDescription))
                    finish(.failure(fe))
                }
                return
            } else if mr.activeDataConnections == 0 && mr.secondsSinceProgress > 300 {
                lost("The sender stopped sending.")
                return
            }
        }
    }

    private func receiveFiles(_ files: [FileEntry], from conn: TCPSocket, into dir: URL,
                              session: TransferSession, senderName: String) throws -> [URL] {
        try Self.prepareDownloadDirectory(dir)
        let resolver = DestinationResolver(root: dir)
        conn.setTimeouts(receive: 60, send: 60)
        session.setState(.transferring)
        let bufSize = FerryProtocol.ioBufferSize
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        defer { buf.deallocate() }

        for f in files {
            let path = try resolver.destination(for: f.name)
            let displayName = DestinationResolver.split(path).1
            session.setCurrentFile(displayName)
            // Bytes go to a hidden `.name.xxxx.ferrypart` and only get the real name once
            // complete and flushed, so a crash or quit never leaves a truncated file that looks done.
            let part = resolver.partialPath(for: path)
            let fd = open(part, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
            guard fd >= 0 else {
                throw FerryError.local("Cannot create \(displayName): \(String(cString: strerror(errno)))")
            }
            var fdOpen = true
            do {
                var left = f.size
                while left > 0 {
                    let n = try conn.readSome(buf, max: Int(min(Int64(bufSize), left)))
                    if n == 0 { throw FerryError.closed }
                    try FileIO.writeAll(fd, buf, n)
                    left -= Int64(n)
                    session.add(n)
                }
                if fsync(fd) != 0 { throw FerryError.local("fsync failed: \(String(cString: strerror(errno)))") }
                close(fd); fdOpen = false
                Quarantine.mark(part, sender: senderName)
                try resolver.commit(part, to: path)
            } catch {
                if fdOpen { close(fd) }
                unlink(part) // drop the partially written file
                throw error
            }
        }
        return resolver.topLevelItems
    }
}

extension TransferServer {
    /// Creates the download folder if needed and verifies we can create files in it.
    public static func prepareDownloadDirectory(_ dir: URL) throws {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw FerryError.local("Cannot create \(dir.path): \(error.localizedDescription)")
        }
        let probe = dir.appendingPathComponent(".ferry-write-test-\(UInt32.random(in: 0...UInt32.max))\(DestinationResolver.partialSuffix)")
        let fd = open(probe.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            throw FerryError.local("Cannot write to \(dir.path): \(String(cString: strerror(errno)))")
        }
        close(fd)
        unlink(probe.path)
    }
}

/// Marks received files like browser/AirDrop downloads so Gatekeeper checks apps and scripts on first open.
enum Quarantine {
    static func mark(_ path: String, sender: String) {
        var u = URL(fileURLWithPath: path)
        var v = URLResourceValues()
        v.quarantineProperties = [
            "LSQuarantineAgentName": "Ferry",
            "LSQuarantineType": "LSQuarantineTypeOtherDownload",
            "LSQuarantineOriginURL": "ferry://" + (sender.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? "device"),
        ]
        try? u.setResourceValues(v)
    }
}

enum FileIO {
    static func writeAll(_ fd: Int32, _ ptr: UnsafeRawPointer, _ count: Int) throws {
        var off = 0
        while off < count {
            let n = write(fd, ptr + off, count - off)
            if n < 0 {
                if errno == EINTR { continue }
                throw FerryError.local("Write failed: \(String(cString: strerror(errno)))")
            }
            off += n
        }
    }
}

/// One-shot, thread-safe decision slot.
final class DecisionBox: @unchecked Sendable {
    private let cond = NSCondition()
    private var value: OfferDecision?

    func set(_ d: OfferDecision) {
        cond.lock()
        if value == nil {
            value = d
            cond.broadcast()
        }
        cond.unlock()
    }

    func wait(timeout: TimeInterval) -> OfferDecision? {
        cond.lock()
        defer { cond.unlock() }
        if value == nil && timeout > 0 { _ = cond.wait(until: Date().addingTimeInterval(timeout)) }
        return value
    }
}
