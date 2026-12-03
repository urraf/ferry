import Foundation

/// Live state of one transfer (either direction). Thread-safe; `onUpdate` is invoked
/// from an I/O thread, throttled to at most 10 calls per second for byte progress
/// (state changes are delivered immediately).
public final class TransferSession: @unchecked Sendable {
    public enum Direction: Sendable { case send, receive }

    public enum State: Sendable, Equatable {
        case connecting
        case waitingForAcceptance
        case transferring
        case finishing
        /// Sender: the connection dropped; retrying every 3 s (message = last error).
        case reconnecting(String)
        case done
        case declined(String)
        case failed(String)
        case cancelled
        /// Sender gave up reconnecting; can be resumed (message = last error).
        case paused(String)

        public var isFinished: Bool {
            switch self {
            case .done, .declined, .failed, .cancelled, .paused: return true
            default: return false
            }
        }
    }

    public struct Snapshot: Sendable {
        public var state: State
        /// Bytes that are complete on the receiver, including bytes received in earlier attempts.
        public var bytesDone: Int64
        public var totalBytes: Int64
        /// Smoothed transfer rate in bytes/second (average of this attempt once done).
        public var bytesPerSecond: Double
        public var etaSeconds: Double?
        public var currentFile: String?
        public var elapsed: TimeInterval
        /// Bytes that were already present when this attempt started (resume).
        public var resumedBytes: Int64 = 0
        /// True if this transfer continues an earlier, interrupted one.
        public var isResume = false
        /// Payload bytes actually moved over the network by this session (all attempts).
        public var wireBytes: Int64 = 0
        /// Parallel data connections in use (1 for the sequential v1 flow).
        public var streams = 1

        public init(state: State, bytesDone: Int64, totalBytes: Int64, bytesPerSecond: Double,
                    etaSeconds: Double?, currentFile: String?, elapsed: TimeInterval) {
            self.state = state
            self.bytesDone = bytesDone
            self.totalBytes = totalBytes
            self.bytesPerSecond = bytesPerSecond
            self.etaSeconds = etaSeconds
            self.currentFile = currentFile
            self.elapsed = elapsed
        }

        public var fraction: Double {
            totalBytes > 0 ? min(1, Double(bytesDone) / Double(totalBytes)) : (state == .done ? 1 : 0)
        }

        /// Bytes moved in the current attempt.
        public var transferredBytes: Int64 { max(0, bytesDone - resumedBytes) }
    }

    public let id = UUID()
    public let direction: Direction
    public let peerName: String
    public let fileCount: Int
    public let totalBytes: Int64

    private let lock = NSLock()
    private var _onUpdate: ((Snapshot) -> Void)?
    private var state: State = .connecting
    private var bytesDone: Int64 = 0
    private var baseBytes: Int64 = 0
    private var resumed = false
    private var wire: Int64 = 0
    private var streams = 1
    private var currentFile: String?
    /// Start of the current attempt's byte flow (rate base) and when it ended.
    private var startTime: TimeInterval?
    private var endTime: TimeInterval?
    private var lastEmit: TimeInterval = 0
    private var lastEmitBytes: Int64 = 0
    private var ema: Double = 0
    private var sockets: [TCPSocket] = []
    private var cancelRequested = false
    /// Keeps the Mac from idle-sleeping (and Ferry out of App Nap) while this transfer runs.
    private var activity: NSObjectProtocol?

    public init(direction: Direction, peerName: String, fileCount: Int, totalBytes: Int64) {
        self.direction = direction
        self.peerName = peerName
        self.fileCount = fileCount
        self.totalBytes = totalBytes
    }

    deinit {
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
    }

    public var onUpdate: ((Snapshot) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onUpdate }
        set { lock.lock(); _onUpdate = newValue; lock.unlock() }
    }

    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelRequested }

    /// Cancels the transfer by closing its sockets (protocol: either side cancels by closing).
    public func cancel() {
        lock.lock()
        cancelRequested = true
        let s = sockets
        lock.unlock()
        for x in s { x.cancel() }
    }

    /// Registers a socket that `cancel()` must abort (control and data connections).
    func attach(_ s: TCPSocket) {
        lock.lock()
        sockets.removeAll { $0.isClosed }
        sockets.append(s)
        let c = cancelRequested
        lock.unlock()
        if c { s.cancel() }
    }

    func detach(_ s: TCPSocket) {
        lock.lock(); sockets.removeAll { $0 === s }; lock.unlock()
    }

    public func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return makeSnapshot(now: ProcessInfo.processInfo.systemUptime)
    }

    private func makeSnapshot(now: TimeInterval) -> Snapshot {
        let end = endTime ?? now
        let elapsed = startTime.map { max(0, end - $0) } ?? 0
        var rate = ema
        if state.isFinished || state == .finishing, elapsed > 0 { rate = Double(bytesDone - baseBytes) / elapsed }
        var eta: Double?
        if state == .transferring, rate > 1 { eta = Double(totalBytes - bytesDone) / rate }
        var s = Snapshot(state: state, bytesDone: bytesDone, totalBytes: totalBytes, bytesPerSecond: max(0, rate),
                         etaSeconds: eta, currentFile: currentFile, elapsed: elapsed)
        s.resumedBytes = baseBytes
        s.isResume = resumed
        s.wireBytes = wire
        s.streams = streams
        return s
    }

    func setState(_ s: State) {
        lock.lock()
        if state.isFinished { lock.unlock(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if s == .transferring && startTime == nil {
            startTime = now
            lastEmit = now
            lastEmitBytes = bytesDone
        }
        if (s.isFinished || s == .finishing) && endTime == nil { endTime = now }
        if case .reconnecting = s { startTime = nil; endTime = nil; ema = 0 }
        state = s
        if s.isFinished {
            if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        } else if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "Ferry transfer with \(peerName)")
        }
        let snap = makeSnapshot(now: now)
        let cb = _onUpdate
        lock.unlock()
        cb?(snap)
    }

    /// Starts a (resumed) attempt: `n` bytes are already complete on the receiver.
    /// The rate is measured from here on, so resumed bytes never inflate MB/s.
    func setInitialBytes(_ n: Int64, resumed isResume: Bool, streams count: Int) {
        lock.lock()
        bytesDone = n
        baseBytes = n
        resumed = resumed || isResume
        streams = max(1, count)
        startTime = nil
        endTime = nil
        ema = 0
        lastEmitBytes = n
        lock.unlock()
    }

    func setCurrentFile(_ name: String) {
        lock.lock(); currentFile = name; lock.unlock()
    }

    func add(_ n: Int) {
        lock.lock()
        bytesDone += Int64(n)
        wire += Int64(n)
        let now = ProcessInfo.processInfo.systemUptime
        let dt = now - lastEmit
        guard dt >= 0.1 || bytesDone == totalBytes else { lock.unlock(); return }
        if dt > 0 {
            let inst = Double(bytesDone - lastEmitBytes) / dt
            ema = ema == 0 ? inst : 0.25 * inst + 0.75 * ema
        }
        lastEmit = now
        lastEmitBytes = bytesDone
        let snap = makeSnapshot(now: now)
        let cb = _onUpdate
        lock.unlock()
        cb?(snap)
    }
}
