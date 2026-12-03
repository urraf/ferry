import Darwin
import Foundation

/// Set of completed chunk numbers of one file (a bitmap; count is bounded by `FerryV11.maxTotalChunks`).
public struct ChunkSet: Sendable, Equatable {
    public let count: Int
    private var words: [UInt64]
    public private(set) var filled: Int = 0

    public init(count: Int) {
        precondition(count >= 0)
        self.count = count
        words = [UInt64](repeating: 0, count: (count + 63) / 64)
    }

    public var isComplete: Bool { filled == count }
    public var isEmpty: Bool { filled == 0 }

    public func contains(_ i: Int) -> Bool {
        guard i >= 0, i < count else { return false }
        return words[i >> 6] & (1 << UInt64(i & 63)) != 0
    }

    /// Returns true if `i` was newly inserted. Out-of-range values are ignored.
    @discardableResult
    public mutating func insert(_ i: Int) -> Bool {
        guard i >= 0, i < count else { return false }
        let bit: UInt64 = 1 << UInt64(i & 63)
        if words[i >> 6] & bit != 0 { return false }
        words[i >> 6] |= bit
        filled += 1
        return true
    }

    public mutating func removeAll() {
        for k in words.indices { words[k] = 0 }
        filled = 0
    }

    /// Inserts half-open ranges `[[start, end), …]` from untrusted JSON; invalid entries are skipped
    /// and everything is clamped to `0..<count`.
    public mutating func insert(rangesJSON v: Any?) {
        guard let arr = v as? [Any] else { return }
        for r in arr {
            guard let pair = r as? [Any], pair.count == 2,
                  let s = jsonInt64(pair[0]), let e = jsonInt64(pair[1]), s < e else { continue }
            let lo = Int(min(s, Int64(count))), hi = Int(min(e, Int64(count)))
            if lo >= hi { continue }
            insert(range: lo..<hi)
        }
    }

    public mutating func insert(range: Range<Int>) {
        for i in range { insert(i) }
    }

    /// Completed chunks as sorted half-open ranges.
    public var ranges: [Range<Int>] {
        var out: [Range<Int>] = []
        var start: Int?
        var i = 0
        while i < count {
            let w = words[i >> 6]
            // Fast path over whole 64-chunk words that are all-set or all-clear.
            if i & 63 == 0 && i + 64 <= count && (w == 0 || w == UInt64.max) {
                if w == 0, let s = start { out.append(s..<i); start = nil }
                if w == UInt64.max, start == nil { start = i }
                i += 64
                continue
            }
            if w & (1 << UInt64(i & 63)) != 0 {
                if start == nil { start = i }
            } else if let s = start {
                out.append(s..<i); start = nil
            }
            i += 1
        }
        if let s = start { out.append(s..<count) }
        return out
    }

    public var rangesJSON: [[Int]] { ranges.map { [$0.lowerBound, $0.upperBound] } }

    /// Highest completed chunk, if any.
    public var last: Int? { ranges.last.map { $0.upperBound - 1 } }
}

/// What the receiver persists in `.ferry-partial/<transferId>/state.json`.
struct PartialState: Codable {
    struct File: Codable, Equatable {
        var name: String
        var size: Int64
    }
    var version = 1
    var senderId: String
    var senderName: String
    var transferId: String
    var chunkSize: Int64
    var files: [File]
    var accepted: Bool
    var created: Double
    var updated: Double
    /// Per file: completed chunk ranges `[[start, end), …]`.
    var done: [[[Int]]]
    /// Per file: final path once moved into place (nil = still partial).
    var finals: [String?]
    /// Sanitized top folder → resolved folder name (collision handling once per transfer).
    var topFolders: [String: String]
}

/// Receiver-side partial-transfer store under `<download dir>/.ferry-partial/`.
/// All paths are plain strings and every directory is checked with lstat (never follows symlinks).
public enum PartialStore {
    static let stateFile = "state.json"
    static let maxStateBytes = 64 << 20

    static func rootDir(_ downloadRoot: String) -> String {
        Sanitizer.join(downloadRoot, FerryV11.partialDirName)
    }

    static func isRealDirectory(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// Creates `dir` (mode 0700) if missing and verifies it is a real directory.
    static func ensureDirectory(_ path: String) throws {
        if mkdir(path, 0o700) != 0 && errno != EEXIST {
            throw FerryError.local("Cannot create \(path): \(String(cString: strerror(errno)))")
        }
        guard isRealDirectory(path) else { throw FerryError.local("\(path) is not a folder") }
    }

    static func transferDir(_ downloadRoot: String, _ transferId: String) -> String? {
        guard FerryV11.isValidTransferId(transferId) else { return nil }
        return Sanitizer.join(rootDir(downloadRoot), transferId.lowercased())
    }

    static func partPath(_ dir: String, _ index: Int) -> String {
        Sanitizer.join(dir, "\(index).part")
    }

    /// Reads a state file (bounded size, no symlinks).
    static func load(_ dir: String) -> PartialState? {
        guard isRealDirectory(dir) else { return nil }
        let fd = open(Sanitizer.join(dir, stateFile), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0,
              st.st_size <= maxStateBytes else { return nil }
        var data = Data(count: Int(st.st_size))
        let ok: Bool = data.withUnsafeMutableBytes { raw in
            var off = 0
            while off < raw.count {
                let n = read(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        guard ok else { return nil }
        return try? JSONDecoder().decode(PartialState.self, from: data)
    }

    /// Atomically replaces the state file (write temp, then rename).
    static func save(_ state: PartialState, in dir: String) throws {
        let data = try JSONEncoder().encode(state)
        let tmp = Sanitizer.join(dir, stateFile + ".tmp")
        unlink(tmp)
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw FerryError.local("Cannot save resume state: \(String(cString: strerror(errno)))") }
        do {
            try data.withUnsafeBytes { raw in try FileIO.writeAll(fd, raw.baseAddress!, raw.count) }
        } catch {
            close(fd); unlink(tmp)
            throw error
        }
        close(fd)
        guard rename(tmp, Sanitizer.join(dir, stateFile)) == 0 else {
            let e = String(cString: strerror(errno))
            unlink(tmp)
            throw FerryError.local("Cannot save resume state: \(e)")
        }
    }

    /// Deletes the partial state of one transfer (user declined / cancelled on this side).
    public static func discard(downloadRoot: URL, transferId: String) {
        guard let dir = transferDir(DestinationResolver(root: downloadRoot).rootPath, transferId),
              isRealDirectory(dir) else { return }
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// Removes partial transfers not touched for `olderThan` (default 7 days). Returns how many.
    @discardableResult
    public static func removeExpired(in downloadRoot: URL, olderThan: TimeInterval = FerryV11.partialTTL) -> Int {
        let root = rootDir(DestinationResolver(root: downloadRoot).rootPath)
        guard isRealDirectory(root),
              let names = try? FileManager.default.contentsOfDirectory(atPath: root) else { return 0 }
        let cutoff = Date().timeIntervalSince1970 - olderThan
        var removed = 0
        for n in names {
            let dir = Sanitizer.join(root, n)
            var st = stat()
            guard lstat(dir, &st) == 0 else { continue }
            if (st.st_mode & S_IFMT) != S_IFDIR {
                // Nothing but transfer folders belongs here.
                if !n.hasPrefix(".") || Double(st.st_mtimespec.tv_sec) < cutoff { unlink(dir); removed += 1 }
                continue
            }
            // Age = last state update (falls back to the folder's mtime).
            var age = Double(st.st_mtimespec.tv_sec)
            var sst = stat()
            if lstat(Sanitizer.join(dir, stateFile), &sst) == 0 { age = max(age, Double(sst.st_mtimespec.tv_sec)) }
            if age < cutoff || !FerryV11.isValidTransferId(n) {
                if (try? FileManager.default.removeItem(atPath: dir)) != nil { removed += 1 }
            }
        }
        return removed
    }
}
