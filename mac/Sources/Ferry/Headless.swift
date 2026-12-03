import Darwin
import FerryCore
import Foundation

/// Command-line test modes that drive the exact same core code as the GUI:
///
///   Ferry --headless-receive DIR [--auto-accept] [--port P] [--name N] [--once] [--advertise] [--v1]
///   Ferry --headless-send HOST[:PORT] [--streams N] [--fail-after BYTES] [--reconnect] [--v1] [--id ID] FILE_OR_FOLDER...
///   Ferry --headless-send-text HOST[:PORT] TEXT
///   Ferry --headless-discover [SECONDS]
enum Headless {
    static let usage = """
    usage:
      Ferry --headless-receive DIR [--auto-accept] [--port P] [--name N] [--once] [--advertise] [--v1] [--id ID]
      Ferry --headless-send HOST[:PORT] [options] FILE_OR_FOLDER...
          --streams N        parallel data connections (v1.1, default 4)
          --fail-after BYTES drop every connection after BYTES of payload (e.g. 200M) to test resume
          --reconnect        auto-reconnect (every 3 s, up to 2 min) instead of failing
          --v1               plain v1 offer (no resume / multistream)
          --id ID            sender id (default: stable per machine) — resume needs the same id
      Ferry --headless-send-text HOST[:PORT] TEXT
      Ferry --headless-discover [SECONDS]
    """

    /// Returns an exit code if a headless mode was requested, nil to start the GUI.
    static func runIfRequested(_ argv: [String]) -> Int32? {
        let args = Array(argv.dropFirst())
        guard let mode = args.first, mode.hasPrefix("--headless") else { return nil }
        setvbuf(stdout, nil, _IOLBF, 0)
        signal(SIGPIPE, SIG_IGN)
        let rest = Array(args.dropFirst())
        switch mode {
        case "--headless-receive": return receive(rest)
        case "--headless-send": return send(rest)
        case "--headless-send-text": return sendText(rest)
        case "--headless-discover": return discover(rest)
        default:
            err(usage)
            return 2
        }
    }

    static func err(_ s: String) {
        FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
    }

    static func identity(name: String? = nil, port: UInt16 = 0, id: String? = nil) -> LocalIdentity {
        let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        return LocalIdentity(id: id ?? stableId, name: name ?? "\(host) (headless)", platform: "mac", port: port)
    }

    /// Stable per machine (so re-running a send resumes), but different from the GUI app's id.
    static let stableId: String = {
        let seed = "ferry-headless:" + (ProcessInfo.processInfo.hostName) + ":" + NSUserName()
        let h = Hash.sha256Hex(Data(seed.utf8))
        let c = Array(h)
        return "\(String(c[0..<8]))-\(String(c[8..<12]))-\(String(c[12..<16]))-\(String(c[16..<20]))-\(String(c[20..<32]))"
    }()

    /// "200M", "1.5G", "4096" → bytes.
    static func parseBytes(_ s: String) -> Int64? {
        let t = s.trimmingCharacters(in: .whitespaces).uppercased()
        let mult: [Character: Double] = ["K": 1024, "M": 1_048_576, "G": 1_073_741_824]
        if let last = t.last, let m = mult[last], let v = Double(t.dropLast()), v >= 0 { return Int64(v * m) }
        return Int64(t)
    }

    static func progressPrinter(label: String) -> (TransferSession.Snapshot) -> Void {
        return { s in
            guard s.state == .transferring || s.state == .finishing else { return }
            let pct = s.totalBytes > 0 ? 100.0 * Double(s.bytesDone) / Double(s.totalBytes) : 100
            let line = String(format: "\r%@ %5.1f%%  %9.1f / %.1f MB  %7.1f MB/s  %@   ",
                              label, pct, Double(s.bytesDone) / 1e6, Double(s.totalBytes) / 1e6,
                              s.bytesPerSecond / 1e6, Fmt.eta(s.etaSeconds))
            FileHandle.standardError.write(line.data(using: .utf8)!)
        }
    }

    static func summary(_ s: TransferSession.Snapshot) -> String {
        let secs = max(s.elapsed, 1e-6)
        var t = String(format: "%.1f MB in %.2f s = %.1f MB/s", Double(s.transferredBytes) / 1e6, secs,
                       Double(s.transferredBytes) / 1e6 / secs)
        t += " [streams=\(s.streams) wire=\(s.wireBytes) resumed=\(s.resumedBytes)\(s.isResume ? " RESUME" : "")]"
        return t
    }

    // MARK: receive

    final class Receiver: TransferServerDelegate, @unchecked Sendable {
        let dir: URL
        let autoAccept: Bool
        let once: Bool
        let promptLock = NSLock()

        init(dir: URL, autoAccept: Bool, once: Bool) {
            self.dir = dir
            self.autoAccept = autoAccept
            self.once = once
        }

        func finish(_ code: Int32) {
            if once { exit(code) }
        }

        func transferServer(_ server: TransferServer, didReceive offer: IncomingOffer,
                            decide: @escaping @Sendable (OfferDecision) -> Void) {
            let o = offer.offer
            let what = o.isText ? "text" : "\(o.files.count) file(s), \(Fmt.bytes(o.totalSize))"
            print("[receive] offer from \(o.senderName) (\(o.platform), \(offer.remoteAddress)): \(what)"
                  + (offer.isResumable ? " [v1.1 tid=\(o.transferId ?? "")]" : " [v1]"))
            for f in o.files.prefix(20) { print("    \(f.name)  (\(f.size) B)") }
            if o.files.count > 20 { print("    … and \(o.files.count - 20) more") }
            if offer.isResume {
                print("[receive] resuming (previously accepted; \(offer.resumeBytes) bytes already here) — auto-accept")
                decide(.accept)
                return
            }
            if autoAccept { decide(.accept); return }
            Thread.detachNewThread { [promptLock] in
                promptLock.lock(); defer { promptLock.unlock() }
                print("Accept? [y/N] (120 s) ", terminator: "")
                fflush(stdout)
                let line = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
                decide(line == "y" || line == "yes" ? .accept : .decline(.declined))
            }
        }

        func transferServer(_ server: TransferServer, offerWithdrawn offer: IncomingOffer, timedOut: Bool) {
            print("[receive] offer from \(offer.offer.senderName) \(timedOut ? "timed out" : "was withdrawn")")
        }

        func transferServer(_ server: TransferServer, didStart session: TransferSession, for offer: IncomingOffer) {
            session.onUpdate = Headless.progressPrinter(label: "[receive]")
        }

        func transferServer(_ server: TransferServer, didReceiveText text: String, from offer: IncomingOffer) {
            print("[receive] text from \(offer.offer.senderName):\n\(text)")
            print("[receive] TEXT-SHA256 \(Hash.sha256Hex(Data(text.utf8)))")
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { self.finish(0) }
        }

        func transferServer(_ server: TransferServer, session: TransferSession, for offer: IncomingOffer,
                            didFinish result: Result<[URL], FerryError>) {
            let s = session.snapshot()
            FileHandle.standardError.write("\n".data(using: .utf8)!)
            switch result {
            case .success(let items):
                print("[receive] saved \(session.fileCount) file(s): \(Headless.summary(s)) -> \(dir.path)")
                for i in items { print("    \(i.path)") }
                finish(0)
            case .failure(let e):
                print("[receive] FAILED: \(e.localizedDescription) [wire=\(s.wireBytes) done=\(s.bytesDone)]")
                finish(1)
            }
        }

        func downloadDirectory(for server: TransferServer) -> URL { dir }
    }

    static func receive(_ a: [String]) -> Int32 {
        guard let dirArg = a.first, !dirArg.hasPrefix("--") else { err(usage); return 2 }
        var port = FerryProtocol.tcpPort
        var name: String?
        var auto = false, once = false, advertise = false, v1 = false
        var id: String?
        var i = 1
        while i < a.count {
            switch a[i] {
            case "--auto-accept": auto = true
            case "--once": once = true
            case "--advertise": advertise = true
            case "--v1": v1 = true
            case "--id":
                i += 1
                guard i < a.count else { err("bad --id"); return 2 }
                id = a[i]
            case "--port":
                i += 1
                guard i < a.count, let p = UInt16(a[i]) else { err("bad --port"); return 2 }
                port = p
            case "--name":
                i += 1
                guard i < a.count else { err("bad --name"); return 2 }
                name = a[i]
            default:
                err("unknown option \(a[i])\n\(usage)"); return 2
            }
            i += 1
        }
        let dir = URL(fileURLWithPath: (dirArg as NSString).expandingTildeInPath).standardizedFileURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rx = Receiver(dir: dir, autoAccept: auto, once: once)
        let server = TransferServer()
        server.enableV11 = !v1
        server.delegate = rx
        let removed = PartialStore.removeExpired(in: dir)
        if removed > 0 { print("[receive] removed \(removed) expired partial transfer(s)") }
        let bound: UInt16
        do { bound = try server.start(preferredPort: port) } catch {
            err("cannot listen: \(error.localizedDescription)")
            return 1
        }
        let me = identity(name: name, port: bound, id: id)
        var discovery: Discovery?
        if advertise {
            let d = Discovery(identity: me)
            d.log = { Headless.err("[discovery] \($0)") }
            d.start()
            discovery = d
        }
        print("[receive] listening on TCP \(bound) as \"\(me.name)\" -> \(dir.path)\(auto ? " (auto-accept)" : "")")
        withExtendedLifetime((server, rx, discovery)) { dispatchMain() }
    }

    // MARK: send

    static func target(_ s: String) -> (String, UInt16)? {
        Net.parseHostPort(s)
    }

    static func send(_ a: [String]) -> Int32 {
        guard a.count >= 2, let (host, port) = target(a[0]) else { err(usage); return 2 }
        var opts = TransferClient.SendOptions()
        opts.autoReconnect = false
        var id: String?
        var paths: [String] = []
        var i = 1
        while i < a.count {
            switch a[i] {
            case "--streams":
                i += 1
                guard i < a.count, let n = Int(a[i]), n >= 1, n <= 8 else { err("bad --streams"); return 2 }
                opts.streams = n
            case "--fail-after":
                i += 1
                guard i < a.count, let b = parseBytes(a[i]) else { err("bad --fail-after"); return 2 }
                opts.failAfterBytes = b
            case "--reconnect": opts.autoReconnect = true
            case "--v1": opts.useV11 = false
            case "--id":
                i += 1
                guard i < a.count else { err("bad --id"); return 2 }
                id = a[i]
            default: paths.append(a[i])
            }
            i += 1
        }
        let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let items: [TransferClient.Item]
        do { items = try TransferClient.collect(urls) } catch {
            err("error: \(error.localizedDescription)")
            return 1
        }
        guard !items.isEmpty else { err("nothing to send (empty folders?)"); return 1 }
        let me = identity(id: id)
        let session = TransferClient.makeSession(items: items, peerName: host)
        var lastState: TransferSession.State?
        let printer = progressPrinter(label: "[send]")
        session.onUpdate = { s in
            if s.state != lastState {
                lastState = s.state
                if s.state == .waitingForAcceptance {
                    err("[send] offered \(items.count) file(s), \(Fmt.bytes(session.totalBytes)) to \(host):\(port), waiting…")
                }
                if case .reconnecting(let why) = s.state { err("\n[send] reconnecting… (\(why))") }
                if s.state == .transferring && s.isResume {
                    err("[send] resuming: \(s.resumedBytes) bytes already on the receiver")
                }
            }
            printer(s)
        }
        do {
            try TransferClient.sendFiles(items, host: host, port: port, identity: me, session: session, options: opts)
            err("")
            print("[send] done: \(items.count) file(s), \(summary(session.snapshot()))")
            return 0
        } catch {
            err("")
            let s = session.snapshot()
            print("[send] FAILED: \(error.localizedDescription) [wire=\(s.wireBytes) acknowledged=\(s.bytesDone)]")
            return 1
        }
    }

    static func sendText(_ a: [String]) -> Int32 {
        guard a.count >= 2, let (host, port) = target(a[0]) else { err(usage); return 2 }
        let text = a.dropFirst().joined(separator: " ")
        let session = TransferSession(direction: .send, peerName: host, fileCount: 0, totalBytes: 0)
        do {
            try TransferClient.sendText(text, host: host, port: port, identity: identity(), session: session)
            print("[send] text delivered (\(text.utf8.count) bytes, sha256 \(Hash.sha256Hex(Data(text.utf8))))")
            return 0
        } catch {
            print("[send] FAILED: \(error.localizedDescription)")
            return 1
        }
    }

    // MARK: discover

    static func discover(_ a: [String]) -> Int32 {
        let seconds = a.first.flatMap(Double.init) ?? 6
        let d = Discovery(identity: identity())
        // Discover only: we have no listener, so never advertise port 0 (Bonjour or beacon).
        d.setAdvertising(false)
        d.log = { Headless.err("[discovery] \($0)") }
        d.onChange = { peers in
            print("[discover] \(peers.count) peer(s): " + peers.map { "\($0.name)@\($0.host):\($0.port)" }.joined(separator: ", "))
        }
        d.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            let peers = d.peers
            print("Peers (\(peers.count)):")
            for p in peers {
                let via = [p.viaBonjour ? "bonjour" : nil, p.viaBeacon ? "beacon" : nil].compactMap { $0 }.joined(separator: "+")
                print("  \(p.name.padding(toLength: 30, withPad: " ", startingAt: 0)) \(p.platform.padding(toLength: 8, withPad: " ", startingAt: 0)) \(p.host):\(p.port)  [\(via)]  id=\(p.id)")
            }
            exit(0)
        }
        dispatchMain()
    }
}

import CryptoKit

enum Hash {
    static func sha256Hex(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }
}
