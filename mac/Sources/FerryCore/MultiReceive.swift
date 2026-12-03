import Darwin
import Foundation

/// Receiver side of one v1.1 (resume + multistream) transfer.
///
/// Threading: the control connection's thread owns the lifecycle (prepare → wait → finalize/abort);
/// any number of data-connection threads call `serveData`. All shared state is guarded by `cond`.
/// Part files are written with `pwrite` at chunk offsets, so concurrent connections never share a
/// file position. File descriptors are only closed once no write is in flight (`inflight == 0`).
final class MultiReceive: @unchecked Sendable {
    let token: String
    let offer: Offer
    let chunkSize: Int64
    let dir: String               // .ferry-partial/<transferId>
    let resolver: DestinationResolver
    let session: TransferSession
    private var state: PartialState

    private let cond = NSCondition()
    private var sets: [ChunkSet]
    private var fds: [Int32?]
    private var inflight = 0
    private var closedForWrites = false
    /// Set once by finalize/abort; later calls are no-ops (abort may race with a takeover).
    private var ended = false
    /// The abort/finalize that set `ended` has finished (partial state saved or removed).
    private var endCompleted = false
    /// Another offer for the same transfer took over (the sender reconnected).
    private(set) var superseded = false
    private var dataConns: [ObjectIdentifier: TCPSocket] = [:]
    private var failure: FerryError?
    private var lastProgress = ProcessInfo.processInfo.systemUptime
    private var lastCheckpoint = ProcessInfo.processInfo.systemUptime
    private var checkpointing = false
    private(set) var wireBytes: Int64 = 0
    private(set) var haveBytes: Int64 = 0
    let isResume: Bool

    static let checkpointInterval: TimeInterval = 2

    /// Loads (or creates) the partial state for this offer. Throws if the store cannot be used.
    /// - Parameter previous: a validated state from `Self.existing(...)`, if any.
    init(offer: Offer, root: URL, session: TransferSession, previous: PartialState?) throws {
        guard let tid = offer.transferId, let cs = offer.chunkSize else { throw FerryError.local("not a v1.1 offer") }
        self.offer = offer
        chunkSize = cs
        token = FerryV11.randomToken()
        resolver = DestinationResolver(root: root)
        self.session = session
        let proot = PartialStore.rootDir(resolver.rootPath)
        try PartialStore.ensureDirectory(proot)
        guard let d = PartialStore.transferDir(resolver.rootPath, tid) else { throw FerryError.local("bad transfer id") }
        dir = d
        try PartialStore.ensureDirectory(dir)

        var sets: [ChunkSet] = []
        for f in offer.files {
            sets.append(ChunkSet(count: Int(FerryV11.chunkCount(size: f.size, chunkSize: cs) ?? 0)))
        }
        let now = Date().timeIntervalSince1970
        if var st = previous {
            for i in sets.indices {
                sets[i].insert(rangesJSON: st.done[i])
            }
            st.accepted = true
            st.updated = now
            st.senderName = offer.senderName
            state = st
            resolver.topFolderMap = st.topFolders
        } else {
            state = PartialState(senderId: offer.senderId, senderName: offer.senderName, transferId: tid,
                                 chunkSize: cs, files: offer.files.map { .init(name: $0.name, size: $0.size) },
                                 accepted: true, created: now, updated: now,
                                 done: Array(repeating: [], count: offer.files.count),
                                 finals: Array(repeating: nil, count: offer.files.count), topFolders: [:])
        }
        fds = Array(repeating: nil, count: offer.files.count)
        // Files already moved into place count as complete.
        for i in sets.indices where state.finals[i] != nil {
            sets[i].insert(range: 0..<sets[i].count)
        }
        // Drop chunk records whose part file vanished or is too short (e.g. deleted by the user).
        for i in sets.indices where state.finals[i] == nil && !sets[i].isEmpty {
            var st = stat()
            let p = PartialStore.partPath(dir, i)
            let last = Int64(sets[i].last ?? 0)
            let need = min(offer.files[i].size, (last + 1) * cs)
            if lstat(p, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG || st.st_size < need {
                sets[i].removeAll()
            }
        }
        self.sets = sets
        haveBytes = Self.bytes(of: sets, files: offer.files, chunkSize: cs)
        isResume = previous != nil
        state.done = sets.map { $0.rangesJSON }
        try PartialStore.save(state, in: dir)
    }

    /// A previously stored state for this exact offer (same sender, files, sizes and chunk size), or nil.
    /// A state that does not match is deleted (the same transferId can only mean the same files).
    static func existing(for offer: Offer, root: URL) -> PartialState? {
        guard let tid = offer.transferId, let cs = offer.chunkSize else { return nil }
        let rootPath = DestinationResolver(root: root).rootPath
        guard let dir = PartialStore.transferDir(rootPath, tid), PartialStore.isRealDirectory(dir) else { return nil }
        guard let st = PartialStore.load(dir),
              st.transferId == tid, st.senderId == offer.senderId, st.chunkSize == cs,
              st.files == offer.files.map({ PartialState.File(name: $0.name, size: $0.size) }),
              st.done.count == offer.files.count, st.finals.count == offer.files.count else {
            try? FileManager.default.removeItem(atPath: dir)
            return nil
        }
        var clean = st
        // Never trust a stored final path outside the download folder.
        clean.finals = st.finals.map { p in
            guard let p, DestinationResolver.isInside(DestinationResolver.split(p).0, rootPath) else { return nil }
            return p
        }
        return clean
    }

    /// Bytes covered by completed chunks.
    static func bytes(of sets: [ChunkSet], files: [FileEntry], chunkSize cs: Int64) -> Int64 {
        var total: Int64 = 0
        for (i, s) in sets.enumerated() where i < files.count {
            let size = files[i].size
            for r in s.ranges {
                let start = Int64(r.lowerBound) * cs
                let end = min(size, Int64(r.upperBound) * cs)
                if end > start { total += end - start }
            }
        }
        return total
    }

    static func bytes(of st: PartialState, files: [FileEntry]) -> Int64 {
        var sets: [ChunkSet] = []
        for (i, f) in files.enumerated() {
            var s = ChunkSet(count: Int(FerryV11.chunkCount(size: f.size, chunkSize: st.chunkSize) ?? 0))
            if st.finals[i] != nil { s.insert(range: 0..<s.count) } else { s.insert(rangesJSON: st.done[i]) }
            sets.append(s)
        }
        return bytes(of: sets, files: files, chunkSize: st.chunkSize)
    }

    // MARK: Info

    var have: [[String: Any]] {
        cond.lock(); defer { cond.unlock() }
        var out: [[String: Any]] = []
        for (i, s) in sets.enumerated() where !s.isEmpty {
            out.append(["index": i, "ranges": s.rangesJSON])
        }
        return out
    }

    var isComplete: Bool {
        cond.lock(); defer { cond.unlock() }
        return sets.allSatisfy { $0.isComplete }
    }

    var currentFailure: FerryError? {
        cond.lock(); defer { cond.unlock() }
        return failure
    }

    var secondsSinceProgress: TimeInterval {
        cond.lock(); defer { cond.unlock() }
        return ProcessInfo.processInfo.systemUptime - lastProgress
    }

    var activeDataConnections: Int {
        cond.lock(); defer { cond.unlock() }
        return dataConns.count
    }

    // MARK: Data connections

    /// Serves one data connection until `end`, EOF or an invalid frame (then the connection is closed).
    func serveData(_ conn: TCPSocket) {
        cond.lock()
        guard !closedForWrites, dataConns.count < FerryV11.receiverMaxDataConnections else {
            cond.unlock()
            return
        }
        dataConns[ObjectIdentifier(conn)] = conn
        cond.unlock()
        session.attach(conn)
        defer {
            session.detach(conn)
            cond.lock()
            dataConns[ObjectIdentifier(conn)] = nil
            lastProgress = ProcessInfo.processInfo.systemUptime
            cond.broadcast()
            cond.unlock()
        }
        conn.setTimeouts(receive: 60, send: 30)
        let bufSize = FerryProtocol.ioBufferSize
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        defer { buf.deallocate() }
        while true {
            let f: [String: Any]
            do { f = try conn.readFrame() } catch { return }
            switch f["type"] as? String {
            case "chunk":
                // Validate everything before touching the disk (all values are attacker-controlled).
                guard let idx64 = jsonInt64(f["index"]), idx64 < Int64(offer.files.count),
                      let chunk = jsonInt64(f["chunk"]), let length = jsonInt64(f["length"]) else { return }
                let idx = Int(idx64)
                let size = offer.files[idx].size
                guard let expect = FerryV11.chunkLength(size: size, chunkSize: chunkSize, chunk: chunk),
                      length == expect else { return }
                let offset = chunk * chunkSize // cannot overflow: chunkLength checked it
                do {
                    try receiveChunk(conn, file: idx, offset: offset, length: length, buf: buf, bufSize: bufSize)
                } catch let e as FerryError {
                    if case .local = e { fail(e) } // disk error: abort the whole session
                    return
                } catch { return }
                markDone(file: idx, chunk: Int(chunk))
            case "end":
                return
            default:
                return // unknown frame on a data connection → close it
            }
        }
    }

    private func receiveChunk(_ conn: TCPSocket, file: Int, offset: Int64, length: Int64,
                              buf: UnsafeMutableRawPointer, bufSize: Int) throws {
        var done: Int64 = 0
        while done < length {
            let want = Int(min(Int64(bufSize), length - done))
            let n = try conn.readSome(buf, max: want)
            if n == 0 { throw FerryError.closed }
            let fd = try beginWrite(file)
            defer { endWrite() }
            var off = 0
            while off < n {
                let w = pwrite(fd, buf + off, n - off, off_t(offset + done) + off_t(off))
                if w < 0 {
                    if errno == EINTR { continue }
                    throw FerryError.local("Write failed: \(String(cString: strerror(errno)))")
                }
                off += w
            }
            done += Int64(n)
            session.add(n)
            cond.lock(); wireBytes += Int64(n); cond.unlock()
        }
    }

    /// Returns the part file's fd (opening it lazily) and marks a write in flight.
    private func beginWrite(_ i: Int) throws -> Int32 {
        cond.lock(); defer { cond.unlock() }
        if closedForWrites { throw FerryError.cancelled }
        if let fd = fds[i] { inflight += 1; return fd }
        let fd = try openPart(i)
        fds[i] = fd
        inflight += 1
        return fd
    }

    private func endWrite() {
        cond.lock(); inflight -= 1; cond.broadcast(); cond.unlock()
    }

    private func openPart(_ i: Int) throws -> Int32 {
        let p = PartialStore.partPath(dir, i)
        let fd = open(p, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw FerryError.local("Cannot create \(p): \(String(cString: strerror(errno)))") }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else {
            close(fd)
            throw FerryError.local("Unexpected file at \(p)")
        }
        return fd
    }

    private func markDone(file: Int, chunk: Int) {
        cond.lock()
        sets[file].insert(chunk)
        let now = ProcessInfo.processInfo.systemUptime
        lastProgress = now
        let due = !closedForWrites && !checkpointing && now - lastCheckpoint >= Self.checkpointInterval
        if due { checkpointing = true }
        cond.broadcast()
        cond.unlock()
        if due { checkpoint() }
    }

    private func fail(_ e: FerryError) {
        cond.lock()
        if failure == nil { failure = e }
        cond.broadcast()
        cond.unlock()
    }

    /// Persists progress: snapshot completed chunks → fsync the part files → write state.
    /// (Chunks recorded in the state are therefore always on disk.) Runs every few seconds,
    /// never per chunk.
    private func checkpoint() {
        cond.lock()
        let snap = sets.map { $0.rangesJSON }
        let open = fds.compactMap { $0 }
        inflight += 1 // keeps the fds open while we fsync them
        cond.unlock()
        for fd in open { fsync(fd) }
        cond.lock()
        state.done = snap
        state.updated = Date().timeIntervalSince1970
        let st = state
        cond.unlock()
        try? PartialStore.save(st, in: dir)
        cond.lock()
        inflight -= 1
        checkpointing = false
        lastCheckpoint = ProcessInfo.processInfo.systemUptime
        cond.broadcast()
        cond.unlock()
    }

    // MARK: Control-side lifecycle

    /// After `complete`: waits until every chunk is present, or the data connections are gone and
    /// nothing arrived for a short grace period (a late `join` may still be in the accept queue).
    func waitForAllChunks(timeout: TimeInterval = 120) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock(); defer { cond.unlock() }
        while true {
            if sets.allSatisfy({ $0.isComplete }) { return true }
            if failure != nil || closedForWrites { return false }
            let idle = ProcessInfo.processInfo.systemUptime - lastProgress
            if dataConns.isEmpty && idle > 2 { return false }
            if Date() >= deadline { return false }
            _ = cond.wait(until: Date().addingTimeInterval(0.25))
        }
    }

    /// Stops accepting writes, aborts data connections and waits for in-flight writes.
    private func stopWrites() {
        cond.lock()
        closedForWrites = true
        let conns = Array(dataConns.values)
        cond.unlock()
        for c in conns { c.cancel() }
        cond.lock()
        let deadline = Date().addingTimeInterval(30)
        while inflight > 0 && Date() < deadline { _ = cond.wait(until: Date().addingTimeInterval(0.1)) }
        cond.unlock()
    }

    private func closeFds(sync: Bool) {
        cond.lock()
        let open = fds
        fds = Array(repeating: nil, count: fds.count)
        cond.unlock()
        for case let fd? in open {
            if sync { fsync(fd) }
            close(fd)
        }
    }

    private func markEnded() -> Bool {
        cond.lock(); defer { cond.unlock() }
        if ended { return false }
        ended = true
        return true
    }

    var hasEnded: Bool { cond.lock(); defer { cond.unlock() }; return ended }

    private func completeEnd() {
        cond.lock(); endCompleted = true; cond.broadcast(); cond.unlock()
    }

    /// The sender reconnected with a new offer for the same transfer: stop this session and keep its data.
    /// Returns only after the state is on disk — also when another thread (the old control connection
    /// noticing the drop) is already ending this session — so the new offer's `have` includes every
    /// chunk received so far instead of racing the save and starting over.
    func supersede() {
        cond.lock(); superseded = true; cond.unlock()
        abortKeepingPartial()
        let deadline = Date().addingTimeInterval(10)
        cond.lock()
        while !endCompleted && cond.wait(until: deadline) {}
        cond.unlock()
    }

    /// Control connection dropped / failed: keep the partial data for a later resume.
    func abortKeepingPartial() {
        guard markEnded() else { return }
        defer { completeEnd() }
        stopWrites()
        closeFds(sync: true)
        cond.lock()
        state.done = sets.map { $0.rangesJSON }
        state.updated = Date().timeIntervalSince1970
        let st = state
        cond.unlock()
        try? PartialStore.save(st, in: dir)
    }

    /// The user cancelled on this side: delete everything of this transfer.
    func abortDiscarding() {
        guard markEnded() else { return }
        defer { completeEnd() }
        stopWrites()
        closeFds(sync: false)
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// All chunks present: flush each file once, move it into place, then drop the partial folder.
    /// Returns the top-level items created. On error the state is kept (already moved files are recorded).
    func finalize(senderName: String) throws -> [URL] {
        guard markEnded() else { throw FerryError.cancelled }
        defer { completeEnd() }
        stopWrites()
        cond.lock()
        let ok = sets.allSatisfy { $0.isComplete }
        let open = fds
        fds = Array(repeating: nil, count: fds.count)
        cond.unlock()
        guard ok else {
            for case let fd? in open { fsync(fd); close(fd) }
            state.done = sets.map { $0.rangesJSON }
            try? PartialStore.save(state, in: dir)
            throw FerryError.remoteFailed("incomplete")
        }
        var openFds = open
        defer { for case let fd? in openFds { close(fd) } }
        for (i, f) in offer.files.enumerated() {
            if state.finals[i] != nil { continue }
            let part = PartialStore.partPath(dir, i)
            let fd: Int32
            if let x = openFds[i] { fd = x } else { fd = try openPart(i); openFds[i] = fd }
            // Exact size (covers 0-byte files and any stale tail), one fsync per file, readable perms.
            guard ftruncate(fd, off_t(f.size)) == 0, fsync(fd) == 0 else {
                throw FerryError.local("Cannot finish \(f.name): \(String(cString: strerror(errno)))")
            }
            fchmod(fd, 0o644)
            close(fd); openFds[i] = nil
            Quarantine.mark(part, sender: senderName)
            let path = try resolver.destination(for: f.name)
            let final = try resolver.commit(part, to: path)
            state.finals[i] = final
            state.topFolders = resolver.topFolderMap
            state.updated = Date().timeIntervalSince1970
            try? PartialStore.save(state, in: dir)
        }
        try? FileManager.default.removeItem(atPath: dir)
        // Top-level items (file or first folder) for "Show in Finder".
        var seen = Set<String>()
        var items: [URL] = []
        for case let p? in state.finals {
            guard DestinationResolver.isInside(DestinationResolver.split(p).0, resolver.rootPath) else { continue }
            let rel = String(decoding: Array(p.utf8).dropFirst(resolver.rootPath.utf8.count + 1), as: UTF8.self)
            let top = rel.split(separator: "/", maxSplits: 1).first.map(String.init) ?? rel
            let full = Sanitizer.join(resolver.rootPath, top)
            if seen.insert(full).inserted { items.append(URL(fileURLWithPath: full)) }
        }
        return items
    }
}

/// Live v1.1 sessions, looked up by the token a data connection presents in `join`.
final class SessionRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: MultiReceive] = [:]

    func add(_ s: MultiReceive) { lock.lock(); sessions[s.token] = s; lock.unlock() }
    func remove(_ s: MultiReceive) { lock.lock(); sessions[s.token] = nil; lock.unlock() }
    func find(_ token: String) -> MultiReceive? { lock.lock(); defer { lock.unlock() }; return sessions[token] }
    /// Running sessions of this transfer (a reconnect of the same sender supersedes them).
    func sessions(transferId: String) -> [MultiReceive] {
        lock.lock(); defer { lock.unlock() }
        return sessions.values.filter { $0.offer.transferId == transferId }
    }
}
