import CryptoKit
import Foundation

/// Constants of the Ferry wire protocol v1 (see PROTOCOL.md).
public enum FerryProtocol {
    public static let tcpPort: UInt16 = 47000
    public static let udpPort: UInt16 = 47001
    public static let serviceType = "_ferry._tcp"
    public static let version: UInt8 = 1
    public static let magic: [UInt8] = [0x46, 0x45, 0x52, 0x59] // "FERY"
    public static let maxFrame = 1 << 20
    public static let ioBufferSize = 1 << 20
    public static let socketBufferSize = 4 << 20
    public static let decisionTimeout: TimeInterval = 120
    public static let beaconInterval: TimeInterval = 2
    public static let beaconPeerTTL: TimeInterval = 8
}

/// Who we are on the network.
public struct LocalIdentity: Sendable, Equatable {
    public var id: String
    public var name: String
    public var platform: String
    public var port: UInt16

    public init(id: String, name: String, platform: String = "mac", port: UInt16 = FerryProtocol.tcpPort) {
        self.id = id
        self.name = name
        self.platform = platform
        self.port = port
    }
}

public struct FileEntry: Sendable, Equatable {
    public var name: String
    public var size: Int64
    public var mime: String?

    public init(name: String, size: Int64, mime: String? = nil) {
        self.name = name
        self.size = size
        self.mime = mime
    }
}

/// OFFER frame.
public struct Offer: Sendable {
    public var senderId: String
    public var senderName: String
    public var platform: String
    public var files: [FileEntry]
    public var totalSize: Int64
    public var text: String?
    /// v1.1: `caps`, `transferId`, `chunkSize` (all optional on the wire).
    public var caps: [String] = []
    public var transferId: String?
    public var chunkSize: Int64?

    public init(senderId: String, senderName: String, platform: String, files: [FileEntry], text: String?) {
        self.senderId = senderId
        self.senderName = senderName
        self.platform = platform
        self.files = files
        self.totalSize = Offer.sum(files) ?? Int64.max
        self.text = files.isEmpty ? text : nil
    }

    public var isText: Bool { files.isEmpty }

    /// True if this offer asks for the v1.1 multistream/resume flow and carries valid parameters.
    public var wantsMultistream: Bool {
        !files.isEmpty && caps.contains(FerryV11.capMultistream) && transferId != nil && chunkSize != nil
    }

    /// Total of all sizes, or nil if it does not fit in Int64 (never traps on hostile input).
    static func sum(_ files: [FileEntry]) -> Int64? {
        var total: Int64 = 0
        for f in files {
            let (r, overflow) = total.addingReportingOverflow(f.size)
            if overflow || f.size < 0 { return nil }
            total = r
        }
        return total
    }

    public func json() -> [String: Any] {
        var d: [String: Any] = [
            "type": "offer",
            "senderId": senderId,
            "senderName": senderName,
            "platform": platform,
            "files": files.map { f -> [String: Any] in
                var d: [String: Any] = ["name": f.name, "size": f.size]
                if let m = f.mime { d["mime"] = m }
                return d
            },
            "totalSize": totalSize,
            "text": text.map { $0 as Any } ?? NSNull(),
        ]
        if !caps.isEmpty { d["caps"] = caps }
        if let t = transferId { d["transferId"] = t }
        if let c = chunkSize { d["chunkSize"] = c }
        return d
    }

    /// Lenient parser. Returns nil if the frame is not a structurally valid offer.
    public static func parse(_ d: [String: Any]) -> Offer? {
        guard (d["type"] as? String) == "offer" else { return nil }
        var files: [FileEntry] = []
        if let raw = d["files"], !(raw is NSNull) {
            guard let arr = raw as? [Any] else { return nil }
            for item in arr {
                guard let f = item as? [String: Any],
                      let size = jsonInt64(f["size"]), size >= 0 else { return nil }
                let name = (f["name"] as? String) ?? ""
                let mime = f["mime"] as? String
                files.append(FileEntry(name: name, size: size, mime: mime))
            }
        }
        guard Offer.sum(files) != nil else { return nil }
        let text = d["text"] as? String
        if files.isEmpty && text == nil { return nil }
        var o = Offer(senderId: (d["senderId"] as? String) ?? "",
                      senderName: (d["senderName"] as? String) ?? "Unknown device",
                      platform: (d["platform"] as? String) ?? "",
                      files: files,
                      text: text)
        // v1.1 fields: anything malformed is ignored (→ plain v1 flow), never fatal.
        o.caps = FerryV11.parseCaps(d["caps"])
        if let t = d["transferId"] as? String, FerryV11.isValidTransferId(t) { o.transferId = t.lowercased() }
        if let c = jsonInt64(d["chunkSize"]), c >= FerryV11.minChunkSize, c <= FerryV11.maxChunkSize { o.chunkSize = c }
        return o
    }
}

/// Converts a JSON number (NSNumber) to Int64, rejecting non-integers and booleans.
func jsonInt64(_ v: Any?) -> Int64? {
    guard let n = v as? NSNumber else { return nil }
    if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
    let d = n.doubleValue
    guard d.rounded() == d, d >= 0, d < 9.0e18 else { return nil }
    return n.int64Value
}

/// v1.1 extensions: resume + parallel streams (PROTOCOL.md).
public enum FerryV11 {
    public static let capResume = "resume"
    public static let capMultistream = "multistream"
    public static let caps = [capResume, capMultistream]
    public static let defaultChunkSize: Int64 = 4 << 20
    /// Accepted chunk sizes from a peer. Bounds keep chunk counts (and per-chunk overhead) sane.
    public static let minChunkSize: Int64 = 64 << 10
    public static let maxChunkSize: Int64 = 64 << 20
    /// Parallel data connections the sender opens at most (spec: min(response.streams, 4)).
    public static let senderMaxStreams = 4
    /// What this receiver advertises in RESPONSE `streams`.
    public static let receiverStreams = 4
    /// Hard ceiling of concurrent data connections the receiver tolerates per session.
    public static let receiverMaxDataConnections = 8
    /// Offers with more chunks than this (in total) fall back to v1 (bounds receiver memory:
    /// one bit per chunk → at most 2 MiB of bitmaps).
    public static let maxTotalChunks: Int64 = 1 << 24
    public static let partialTTL: TimeInterval = 7 * 24 * 3600
    public static let partialDirName = ".ferry-partial"
    public static let reconnectInterval: TimeInterval = 3
    public static let reconnectWindow: TimeInterval = 120

    static func parseCaps(_ v: Any?) -> [String] {
        guard let arr = v as? [Any] else { return [] }
        return arr.prefix(32).compactMap { ($0 as? String).map { String($0.prefix(64)) } }
    }

    /// 32 hex characters (case-insensitive).
    public static func isValidTransferId(_ s: String) -> Bool {
        s.utf8.count == 32 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }
    }

    /// Session tokens we accept from a receiver: 1–128 printable ASCII characters.
    public static func isValidToken(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 128 && s.utf8.allSatisfy { $0 > 32 && $0 < 127 }
    }

    /// `ceil(size / chunkSize)` without overflow; nil for invalid input.
    public static func chunkCount(size: Int64, chunkSize: Int64) -> Int64? {
        guard size >= 0, chunkSize > 0 else { return nil }
        return size / chunkSize + (size % chunkSize == 0 ? 0 : 1)
    }

    /// Byte length of `chunk` of a file of `size`, or nil if the chunk does not exist.
    public static func chunkLength(size: Int64, chunkSize: Int64, chunk: Int64) -> Int64? {
        guard let n = chunkCount(size: size, chunkSize: chunkSize), chunk >= 0, chunk < n else { return nil }
        let (start, o) = chunk.multipliedReportingOverflow(by: chunkSize)
        guard !o, start < size else { return nil }
        return min(chunkSize, size - start)
    }

    /// Sum of chunk counts of all files, or nil on overflow/invalid.
    public static func totalChunks(_ files: [FileEntry], chunkSize: Int64) -> Int64? {
        var total: Int64 = 0
        for f in files {
            guard let n = chunkCount(size: f.size, chunkSize: chunkSize) else { return nil }
            let (r, o) = total.addingReportingOverflow(n)
            if o { return nil }
            total = r
        }
        return total
    }

    /// `transferId` = first 32 hex of SHA-256(senderId + "\n" + Σ name\tsize\tmtimeMillis\n).
    public static func transferId(senderId: String, files: [(name: String, size: Int64, mtimeMillis: Int64)]) -> String {
        var s = senderId + "\n"
        for f in files { s += "\(f.name)\t\(f.size)\t\(f.mtimeMillis)\n" }
        return String(SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    /// 32 hex characters from the system CSPRNG.
    public static func randomToken() -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &g)) }.joined()
    }
}

public enum ResponseReason: String, Sendable {
    case declined, busy, timeout, version, error
}

public enum FerryError: LocalizedError, Sendable {
    case connectFailed(String)
    case closed
    case timedOut
    case io(String)
    case badFrame(String)
    case rejected(String)
    case remoteFailed(String)
    case cancelled
    case local(String)
    /// The OFFER would exceed the 1 MiB frame limit (`files` = 0 for a text share).
    case offerTooLarge(files: Int)
    /// Gave up reconnecting; the transfer can be resumed later.
    case paused(String)

    public var errorDescription: String? {
        switch self {
        case .connectFailed(let s): return "Could not connect: \(s)"
        case .closed: return "The connection was closed by the other device."
        case .timedOut: return "The connection timed out."
        case .io(let s): return s
        case .badFrame(let s): return "Protocol error: \(s)"
        case .rejected(let r):
            switch r {
            case "declined": return "The other device declined."
            case "busy": return "The other device is busy."
            case "timeout": return "Nobody answered on the other device."
            case "version": return "The other device runs an incompatible Ferry version."
            default: return "The other device refused (\(r))."
            }
        case .remoteFailed(let s): return "The other device reported a failure: \(s)"
        case .cancelled: return "Cancelled."
        case .local(let s): return s
        case .paused(let s): return "Paused: \(s)"
        case .offerTooLarge(let files):
            if files == 0 { return "This text is too long to send in one share (the limit is about 1 MB)." }
            return "Too many files in one share (\(files)). Zip the folder or send it in smaller parts."
        }
    }
}

enum JSON {
    static func encode(_ obj: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])
    }

    static func decodeObject(_ data: Data) throws -> [String: Any] {
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FerryError.badFrame("frame is not a JSON object")
        }
        return o
    }
}

/// Human-friendly formatting helpers shared by the GUI and headless mode.
public enum Fmt {
    public static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: n)
    }

    public static func rate(_ bytesPerSecond: Double) -> String {
        String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
    }

    public static func eta(_ seconds: Double?) -> String {
        guard let s = seconds, s.isFinite, s >= 0 else { return "" }
        let t = Int(s.rounded())
        if t < 60 { return "\(t) s left" }
        if t < 3600 { return String(format: "%d:%02d left", t / 60, t % 60) }
        return String(format: "%d:%02d:%02d left", t / 3600, (t / 60) % 60, t % 60)
    }
}
