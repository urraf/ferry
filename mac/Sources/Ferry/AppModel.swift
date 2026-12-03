import AppKit
import Combine
import CoreWLAN
import FerryCore
import Foundation
import ServiceManagement
import SwiftUI
import UserNotifications

/// Debug/test launch options (so a test instance never touches the user's settings or port):
///   --defaults-suite NAME   separate UserDefaults domain
///   --port P                preferred TCP port
///   --window-size WxH       initial main window content size
///   --download-dir PATH     receive folder
///   --test-instance         don't advertise; tag the menu bar item "TEST"
///   --udp-port P            discovery beacon port (isolated test instances; default 47001)
///   --debug-no-network      act as if this Mac had no usable local network (banner screenshots)
///   --debug-no-network-for S  same, for the first S seconds only (tests the "network is back" path)
///   --debug-no-peers        ignore every discovered peer (empty-state / "no peers" hint screenshots)
enum LaunchOptions {
    static let args = CommandLine.arguments

    static func value(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static let defaultsSuite = value("--defaults-suite")
    static let port: UInt16 = value("--port").flatMap(UInt16.init) ?? FerryProtocol.tcpPort
    static let isTestInstance = args.contains("--test-instance")
    static let downloadDir = value("--download-dir")
    static let udpPort: UInt16 = value("--udp-port").flatMap(UInt16.init) ?? FerryProtocol.udpPort
    /// `--debug-no-network` (for good) or `--debug-no-network-for S` (then the network "comes back").
    private static let noNetworkUntil: Date? = {
        if args.contains("--debug-no-network") { return .distantFuture }
        return value("--debug-no-network-for").flatMap(Double.init).map { Date().addingTimeInterval($0) }
    }()
    static var debugNoNetwork: Bool { noNetworkUntil.map { Date() < $0 } ?? false }
    static let debugNoPeers = args.contains("--debug-no-peers")
    static let windowSize: NSSize? = {
        guard let v = value("--window-size") else { return nil }
        let p = v.lowercased().split(separator: "x").compactMap { Double($0) }
        return p.count == 2 ? NSSize(width: p[0], height: p[1]) : nil
    }()
    static let defaults: UserDefaults = defaultsSuite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
}

struct TrustedDevice: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var platform: String
    var autoAccept: Bool
}

/// A device shown in the UI: discovered (Bonjour/beacon) or added by IP.
struct Device: Identifiable, Hashable {
    var id: String
    var name: String
    var platform: String
    var host: String
    var port: UInt16
    var isManual: Bool

    var symbol: String {
        if platform.isEmpty && isManual { return "network" }
        return PlatformStyle.symbol(platform)
    }

    var platformLabel: String {
        if platform.isEmpty && isManual { return "Added by IP" }
        return PlatformStyle.label(platform)
    }

    var address: String { "\(host):\(port)" }
}

enum Symbols {
    static let phone: String = first(["smartphone", "iphone.gen3", "iphone"])
    /// Windows PC (tower + display); generic desktop if this macOS lacks "pc".
    static let windowsPC: String = first(["pc", "desktopcomputer"])
    /// Any other / unknown platform.
    static let computer: String = first(["desktopcomputer", "display"])

    private static func first(_ names: [String]) -> String {
        names.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil } ?? names.last!
    }
}

/// Icon, label and avatar colours per `platform` value ("mac", "android", "windows", "cli";
/// anything else is shown as a generic computer). One place, used by cards, chooser, menu bar,
/// popups and Settings.
enum PlatformStyle {
    static func symbol(_ platform: String) -> String {
        switch platform.lowercased() {
        case "android": return Symbols.phone
        case "mac": return "laptopcomputer"
        case "windows": return Symbols.windowsPC
        case "cli": return "terminal"
        default: return Symbols.computer
        }
    }

    static func label(_ platform: String) -> String {
        switch platform.lowercased() {
        case "android": return "Android"
        case "mac": return "Mac"
        case "windows": return "Windows"
        case "cli": return "Command line"
        default: return "Computer"
        }
    }

    static func gradient(_ platform: String) -> [Color] {
        switch platform.lowercased() {
        case "android": return [Color(red: 0.20, green: 0.80, blue: 0.55), Color(red: 0.05, green: 0.55, blue: 0.45)]
        case "mac": return [Color(red: 0.16, green: 0.62, blue: 1.0), Color(red: 0.42, green: 0.30, blue: 1.0)]
        case "windows": return [Color(red: 0.0, green: 0.74, blue: 0.95), Color(red: 0.0, green: 0.40, blue: 0.78)]
        default: return [Color(red: 0.55, green: 0.58, blue: 0.66), Color(red: 0.35, green: 0.38, blue: 0.47)]
        }
    }
}

/// What to send when the user picks a device in the chooser (Dock drop, Open With, Services).
enum ShareContent: Equatable {
    case files([URL])
    case text(String)

    var summary: String {
        switch self {
        case .files(let urls):
            if urls.count == 1 { return urls[0].lastPathComponent }
            return "\(urls.count) items"
        case .text(let t):
            return TextShare.isSingleURL(t) ? "Link" : "Text"
        }
    }
}

/// A file send that gave up reconnecting (or was interrupted by quitting). Persisted so
/// **Resume** works even after a restart: the Mac keeps the source paths.
struct PausedSend: Codable, Identifiable, Equatable {
    var id: UUID
    var deviceId: String
    var deviceName: String
    var platform: String
    var host: String
    var port: UInt16
    var paths: [String]
    var title: String
    var totalBytes: Int64
    var bytesDone: Int64
    var reason: String
    var date: Date

    var device: Device {
        Device(id: deviceId, name: deviceName, platform: platform, host: host, port: port,
               isManual: deviceId.hasPrefix("manual:"))
    }
}

struct PendingShare: Identifiable, Equatable {
    let id = UUID()
    let content: ShareContent
}

/// An incoming offer waiting for the user.
final class PendingOffer: ObservableObject, Identifiable {
    let incoming: IncomingOffer
    private let decideOnce: (OfferDecision) -> Void
    @Published var alwaysAccept = false
    private(set) var decided = false

    var id: UUID { incoming.id }
    var offer: Offer { incoming.offer }

    init(incoming: IncomingOffer, decide: @escaping (OfferDecision) -> Void) {
        self.incoming = incoming
        self.decideOnce = decide
    }

    func decide(_ d: OfferDecision) {
        guard !decided else { return }
        decided = true
        decideOnce(d)
    }
}

/// UI-side mirror of a transfer.
@MainActor
final class TransferItem: ObservableObject, Identifiable {
    enum Kind { case files, text }
    let id: UUID
    let direction: TransferSession.Direction
    let kind: Kind
    let peerName: String
    let title: String
    let session: TransferSession?
    let startedAt = Date()
    @Published var snapshot: TransferSession.Snapshot
    @Published var savedItems: [URL] = []
    @Published var text: String?
    /// Sends: what was sent and to whom (for Resume).
    var files: [URL]?
    var device: Device?

    init(id: UUID = UUID(), direction: TransferSession.Direction, kind: Kind, peerName: String, title: String,
         session: TransferSession?, text: String? = nil) {
        self.id = id
        self.direction = direction
        self.kind = kind
        self.peerName = peerName
        self.title = title
        self.session = session
        self.text = text
        self.snapshot = session?.snapshot() ?? TransferSession.Snapshot(
            state: .connecting, bytesDone: 0, totalBytes: 0, bytesPerSecond: 0, etaSeconds: nil,
            currentFile: nil, elapsed: 0)
    }

    var isFinished: Bool { snapshot.state.isFinished }
    var isPaused: Bool { if case .paused = snapshot.state { return true }; return false }
    var canResume: Bool { isPaused && files != nil && device != nil }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    private let defaults = LaunchOptions.defaults

    let deviceId: String
    @Published var deviceName: String {
        didSet {
            let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            defaults.set(trimmed, forKey: "deviceName")
            // Debounce: re-advertise once typing pauses, not on every keystroke.
            renameWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { if let self { self.discovery.updateIdentity(self.identity) } }
            }
            renameWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
        }
    }
    @Published var downloadDirectory: URL {
        didSet { defaults.set(downloadDirectory.path, forKey: "downloadPath") }
    }
    @Published var receiving: Bool {
        didSet {
            defaults.set(receiving, forKey: "receiving")
            discovery.setAdvertising(receiving && !LaunchOptions.isTestInstance)
        }
    }
    @Published var trusted: [TrustedDevice] {
        didSet { saveTrusted() }
    }
    @Published private(set) var discovered: [Peer] = []
    @Published var manualAddresses: [String] {
        didSet { defaults.set(manualAddresses, forKey: "manualPeers") }
    }
    @Published private(set) var transfers: [TransferItem] = []
    @Published private(set) var pendingOffers: [PendingOffer] = []
    @Published var pendingShare: PendingShare?
    @Published private(set) var listenPort: UInt16 = 0
    @Published private(set) var serverError: String?
    /// "Scanning…" indicator after Refresh (~5 s).
    @Published private(set) var scanning = false
    /// This Mac's Wi-Fi is on the 2.4 GHz band (CoreWLAN; false if unknown).
    @Published private(set) var on24GHz = false
    /// Up IPv4 interfaces (shown so "Add Device by IP" is easy when discovery fails).
    @Published private(set) var localInterfaces: [Net.Interface] = []
    /// This Mac has a usable local network (Wi-Fi, Ethernet, hotspot…; not just VPN/loopback).
    /// False → "Not connected to Wi-Fi" guidance (PROTOCOL.md, Network-state guidance).
    @Published private(set) var hasNetwork = true
    /// On a network, but no peer discovered for ~10 s → "Make sure the other device…" hint.
    @Published private(set) var showNoPeersHint = false
    private var peerlessSince: Date?
    static let noPeersHintDelay: TimeInterval = 10
    /// Bonjour reported "policy denied": Local Network access is off for Ferry.
    @Published private(set) var localNetworkDenied = false
    @Published var playSounds: Bool { didSet { defaults.set(playSounds, forKey: "playSounds") } }
    @Published var showPopups: Bool { didSet { defaults.set(showPopups, forKey: "showPopups") } }
    @Published var showInMenuBar: Bool {
        didSet {
            defaults.set(showInMenuBar, forKey: "showInMenuBar")
            if !showInMenuBar && !showDockIcon { showDockIcon = true } // never leave Ferry unreachable
            StatusBarController.shared.setVisible(showInMenuBar)
        }
    }
    @Published var showDockIcon: Bool {
        didSet {
            defaults.set(showDockIcon, forKey: "showDockIcon")
            if !showDockIcon && !showInMenuBar { showInMenuBar = true }
            applyActivationPolicy()
        }
    }
    @Published private(set) var openAtLoginStatus: String = ""
    /// Last finished receives, newest first (menu bar "Recent").
    @Published private(set) var recentReceived: [TransferItem] = []
    private var pausedSends: [PausedSend] = [] {
        didSet { if let d = try? JSONEncoder().encode(pausedSends) { defaults.set(d, forKey: "pausedSends") } }
    }
    private var scanToken = 0
    /// Offers accepted without a prompt (trusted / resumed): they get the "Receiving…" popup.
    private var autoAccepted = Set<UUID>()
    private var timers: [Timer] = []

    let server = TransferServer()
    let discovery: Discovery
    private var bridge: ServerBridge?
    private var renameWork: DispatchWorkItem?
    private var started = false
    /// Keeps Ferry out of App Nap so beacons go out every 2 s even with the window closed
    /// (idle system sleep stays allowed; each transfer holds its own sleep-preventing activity).
    private var backgroundActivity: NSObjectProtocol?

    private init() {
        if let id = defaults.string(forKey: "deviceId"), !id.isEmpty {
            deviceId = id
        } else {
            deviceId = UUID().uuidString.lowercased()
            defaults.set(deviceId, forKey: "deviceId")
        }
        let defaultName = Host.current().localizedName ?? "My Mac"
        let storedName = defaults.string(forKey: "deviceName") ?? ""
        let initialName = storedName.isEmpty ? defaultName : storedName
        deviceName = initialName
        if let p = defaults.string(forKey: "downloadPath"), !p.isEmpty {
            downloadDirectory = URL(fileURLWithPath: p, isDirectory: true)
        } else {
            downloadDirectory = AppModel.defaultDownloadDirectory
        }
        receiving = defaults.object(forKey: "receiving") as? Bool ?? true
        if let data = defaults.data(forKey: "trusted"),
           let list = try? JSONDecoder().decode([TrustedDevice].self, from: data) {
            trusted = list
        } else {
            trusted = []
        }
        manualAddresses = defaults.stringArray(forKey: "manualPeers") ?? []
        playSounds = defaults.object(forKey: "playSounds") as? Bool ?? true
        showPopups = defaults.object(forKey: "showPopups") as? Bool ?? true
        showInMenuBar = defaults.object(forKey: "showInMenuBar") as? Bool ?? true
        showDockIcon = defaults.object(forKey: "showDockIcon") as? Bool ?? true
        if let d = LaunchOptions.downloadDir { downloadDirectory = URL(fileURLWithPath: d, isDirectory: true) }
        discovery = Discovery(identity: LocalIdentity(id: deviceId, name: initialName, platform: "mac", port: 0),
                              udpPort: LaunchOptions.udpPort)
    }

    nonisolated static var defaultDownloadDirectory: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Ferry", isDirectory: true)
    }

    var identity: LocalIdentity {
        let n = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalIdentity(id: deviceId, name: n.isEmpty ? (Host.current().localizedName ?? "Mac") : n,
                             platform: "mac", port: listenPort)
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        backgroundActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .automaticTerminationDisabled],
            reason: "Ferry is discoverable on the local network")
        prepareDownloadFolder()
        let b = ServerBridge(model: self)
        bridge = b
        server.delegate = b
        do {
            listenPort = try server.start(preferredPort: LaunchOptions.port)
            appLog.info("listening on TCP \(self.listenPort)")
        } catch {
            serverError = error.localizedDescription
            appLog.error("listen failed: \(error.localizedDescription, privacy: .public)")
        }
        discovery.log = { appLog.info("discovery: \($0, privacy: .public)") }
        discovery.onChange = { [weak self] peers in
            MainActor.assumeIsolated {
                self?.discovered = LaunchOptions.debugNoPeers ? [] : peers
                self?.updatePeerHint()
            }
        }
        discovery.onInterfacesChange = { [weak self] ifs in
            MainActor.assumeIsolated {
                self?.localInterfaces = ifs
                self?.updateNetworkState()
                self?.checkWiFiBand()
            }
        }
        discovery.onBonjourError = { [weak self] err in
            MainActor.assumeIsolated {
                // kDNSServiceErr_PolicyDenied: Local Network privacy permission is off.
                self?.localNetworkDenied = err == -65570 || LaunchOptions.args.contains("--debug-lan-denied")
            }
        }
        localInterfaces = Net.ipv4Interfaces()
        hasNetwork = !LaunchOptions.debugNoNetwork && Net.hasLocalNetwork(localInterfaces)
        peerlessSince = Date()
        timers.append(Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                if LaunchOptions.args.contains("--debug-no-network-for") { AppModel.shared.updateNetworkState() }
                AppModel.shared.updatePeerHint()
            }
        })
        if LaunchOptions.args.contains("--debug-lan-denied") { localNetworkDenied = true }
        restorePausedSends()
        checkWiFiBand()
        timers.append(Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in
            MainActor.assumeIsolated { AppModel.shared.checkWiFiBand() }
        })
        // Resume state of interrupted receives expires after 7 days.
        timers.append(Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in
            MainActor.assumeIsolated {
                let dir = AppModel.shared.downloadDirectory
                DispatchQueue.global(qos: .utility).async { PartialStore.removeExpired(in: dir) }
            }
        })
        if !defaults.bool(forKey: "setupGuideShown") {
            defaults.set(true, forKey: "setupGuideShown")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { WindowManager.shared.showSetupGuide() }
        }
        discovery.updateIdentity(identity)
        discovery.setAdvertising(receiving && !LaunchOptions.isTestInstance)
        discovery.start()
        for a in manualAddresses {
            if let (h, _) = Net.parseHostPort(a) { discovery.probe(host: h) }
        }
    }

    // MARK: Devices

    var devices: [Device] {
        var list = discovered.map {
            Device(id: $0.id, name: $0.name, platform: $0.platform, host: $0.host, port: $0.port, isManual: false)
        }
        for a in manualAddresses {
            guard let (h, p) = Net.parseHostPort(a) else { continue }
            if discovered.contains(where: { $0.host == h && $0.port == p }) { continue }
            list.append(Device(id: "manual:\(h):\(p)", name: h, platform: "", host: h, port: p, isManual: true))
        }
        return list
    }

    @discardableResult
    func addManualDevice(_ text: String) -> Bool {
        guard let (h, p) = Net.parseHostPort(text) else { return false }
        let key = "\(h):\(p)"
        if !manualAddresses.contains(key) { manualAddresses.append(key) }
        discovery.probe(host: h)
        return true
    }

    func removeManualDevice(_ d: Device) {
        manualAddresses.removeAll { $0 == d.address }
    }

    /// Discovery refresh (PROTOCOL.md): drop beacon-only peers, 3 announces 300 ms apart,
    /// restart the Bonjour browse; "Scanning…" for ~5 s.
    func refresh() {
        discovery.refresh()
        for a in manualAddresses {
            if let (h, _) = Net.parseHostPort(a) { discovery.probe(host: h) }
        }
        scanning = true
        scanToken += 1
        let token = scanToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            MainActor.assumeIsolated { if self?.scanToken == token { self?.scanning = false } }
        }
    }

    /// Usable LAN interfaces of this Mac (no VPN / loopback / self-assigned), for "Add by IP".
    var lanInterfaces: [Net.Interface] {
        LaunchOptions.debugNoNetwork ? [] : localInterfaces.filter(Net.isLocalNetwork)
    }

    /// Called whenever the interface list changes (NWPathMonitor + periodic re-enumeration in
    /// Discovery). Network back → hide the banner, re-announce and rescan right away.
    func updateNetworkState() {
        let now = !LaunchOptions.debugNoNetwork && Net.hasLocalNetwork(localInterfaces)
        guard now != hasNetwork else { return }
        hasNetwork = now
        appLog.info("local network \(now ? "available" : "lost", privacy: .public)")
        if DebugSnapshots.dir != nil { DebugSnapshots.log("local network \(now ? "available — refreshing" : "lost")") }
        peerlessSince = Date()
        showNoPeersHint = false
        if now && started { refresh() }
    }

    /// "No peer found for ~10 s" while on a network.
    func updatePeerHint() {
        guard hasNetwork, discovered.isEmpty else {
            peerlessSince = nil
            if showNoPeersHint { showNoPeersHint = false }
            return
        }
        let since = peerlessSince ?? Date()
        peerlessSince = since
        let show = Date().timeIntervalSince(since) >= AppModel.noPeersHintDelay
        if show != showNoPeersHint { showNoPeersHint = show }
    }

    /// 2.4 GHz detection via CoreWLAN; silently false when unavailable (no Wi-Fi, no permission…).
    func checkWiFiBand() {
        let band = CWWiFiClient.shared().interface()?.wlanChannel()?.channelBand
        on24GHz = band == .band2GHz || LaunchOptions.args.contains("--debug-24ghz")
    }

    // MARK: Menu bar / Dock / login item

    func applyActivationPolicy() {
        let want: NSApplication.ActivationPolicy = showDockIcon ? .regular : .accessory
        if NSApp.activationPolicy() != want { NSApp.setActivationPolicy(want) }
    }

    var openAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                appLog.error("login item: \(error.localizedDescription, privacy: .public)")
            }
            refreshLoginStatus()
        }
    }

    func refreshLoginStatus() {
        switch SMAppService.mainApp.status {
        case .enabled: openAtLoginStatus = "Ferry opens at login and waits in the menu bar."
        case .requiresApproval: openAtLoginStatus = "Needs approval in System Settings → General → Login Items."
        case .notFound: openAtLoginStatus = "Move Ferry to Applications to use this."
        default: openAtLoginStatus = ""
        }
        objectWillChange.send()
    }

    // MARK: Trust

    func isTrusted(_ id: String) -> Bool { trusted.contains { $0.id == id } }

    func trust(id: String, name: String, platform: String) {
        if let i = trusted.firstIndex(where: { $0.id == id }) {
            trusted[i].name = name
            trusted[i].autoAccept = true
        } else {
            trusted.append(TrustedDevice(id: id, name: name, platform: platform, autoAccept: true))
        }
    }

    func removeTrusted(_ t: TrustedDevice) {
        trusted.removeAll { $0.id == t.id }
    }

    private func saveTrusted() {
        if let data = try? JSONEncoder().encode(trusted) { defaults.set(data, forKey: "trusted") }
    }

    // MARK: Sending

    func send(_ content: ShareContent, to device: Device) {
        switch content {
        case .files(let urls): send(files: urls, to: device)
        case .text(let t): send(text: t, to: device)
        }
    }

    func send(_ content: ShareContent, to devices: [Device]) {
        for d in devices { send(content, to: d) }
    }

    func send(files urls: [URL], to device: Device) {
        guard !urls.isEmpty else { return }
        let me = identity
        let title = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
        // Reconnect: look the device up again by id (its IP may have changed); nudge it meanwhile.
        var opts = TransferClient.SendOptions()
        let disc = discovery
        let deviceId = device.id
        let fallback = (device.host, device.port)
        opts.resolveTarget = {
            if let p = disc.peer(id: deviceId) { return (p.host, p.port) }
            disc.probe(host: fallback.0)
            return fallback
        }
        Thread.detachNewThread { [weak self] in
            let items: [TransferClient.Item]
            do {
                items = try TransferClient.collect(urls)
                if items.isEmpty { throw FerryError.local("There is nothing to send (only empty folders).") }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.reportLocalFailure(title: title, device: device, message: msg) } }
                return
            }
            let session = TransferClient.makeSession(items: items, peerName: device.name)
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let t = items.count == 1 ? (items[0].wireName as NSString).lastPathComponent : title
                    let item = TransferItem(direction: .send, kind: .files, peerName: device.name, title: t, session: session)
                    item.files = urls
                    item.device = device
                    self?.track(item)
                }
                sem.signal()
            }
            sem.wait()
            let result: Result<Void, Error> = Result {
                try TransferClient.sendFiles(items, host: device.host, port: device.port, identity: me, session: session,
                                             options: opts)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.sendFinished(session: session, device: device, result: result) }
            }
        }
    }

    func send(text: String, to device: Device) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let me = identity
        let session = TransferSession(direction: .send, peerName: device.name, fileCount: 0, totalBytes: 0)
        let item = TransferItem(direction: .send, kind: .text, peerName: device.name,
                                title: TextShare.isSingleURL(trimmed) ? "Link" : "Text", session: session, text: trimmed)
        track(item)
        Thread.detachNewThread { [weak self] in
            let result: Result<Void, Error> = Result {
                try TransferClient.sendText(trimmed, host: device.host, port: device.port, identity: me, session: session)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.sendFinished(session: session, device: device, result: result) }
            }
        }
    }

    private func sendFinished(session: TransferSession, device: Device, result: Result<Void, Error>) {
        guard let item = transfers.first(where: { $0.session === session }) else { return }
        item.snapshot = session.snapshot()
        switch result {
        case .success:
            Sounds.sent()
            let what = item.kind == .text ? item.title.lowercased() : item.title
            Notifier.shared.post(title: "Sent to \(device.name)", body: "\(what) delivered.", id: item.id.uuidString)
        case .failure(let e):
            if case FerryError.cancelled = e { return }
            if case FerryError.paused(let why) = e {
                persistPaused(item, reason: why)
                Notifier.shared.post(title: "Paused sending to \(device.name)",
                                     body: "\(item.title) — click Resume in Ferry when the device is back.",
                                     id: item.id.uuidString)
                return
            }
            Notifier.shared.post(title: "Couldn't send to \(device.name)", body: e.localizedDescription, id: item.id.uuidString)
        }
    }

    // MARK: Paused sends (Resume)

    private func persistPaused(_ item: TransferItem, reason: String) {
        guard let files = item.files, let d = item.device else { return }
        pausedSends.removeAll { $0.id == item.id }
        pausedSends.append(PausedSend(id: item.id, deviceId: d.id, deviceName: d.name, platform: d.platform,
                                      host: d.host, port: d.port, paths: files.map(\.path), title: item.title,
                                      totalBytes: item.snapshot.totalBytes, bytesDone: item.snapshot.bytesDone,
                                      reason: reason, date: Date()))
    }

    private func restorePausedSends() {
        guard let data = defaults.data(forKey: "pausedSends"),
              let list = try? JSONDecoder().decode([PausedSend].self, from: data) else { return }
        // Keep for 7 days, like the receiver keeps its partial data.
        let fresh = list.filter { Date().timeIntervalSince($0.date) < FerryV11.partialTTL }
        pausedSends = fresh
        for p in fresh.sorted(by: { $0.date > $1.date }) {
            let item = TransferItem(id: p.id, direction: .send, kind: .files, peerName: p.deviceName, title: p.title,
                                    session: nil)
            item.files = p.paths.map { URL(fileURLWithPath: $0) }
            item.device = p.device
            item.snapshot = TransferSession.Snapshot(state: .paused(p.reason), bytesDone: p.bytesDone,
                                                     totalBytes: p.totalBytes, bytesPerSecond: 0, etaSeconds: nil,
                                                     currentFile: nil, elapsed: 0)
            transfers.append(item)
        }
    }

    /// Quitting mid-send: remember running file sends so they can be resumed after relaunch.
    func pauseRunningSendsForQuit() {
        for item in transfers where item.direction == .send && item.kind == .files && !item.isFinished {
            persistPaused(item, reason: "Ferry was quit")
        }
    }

    /// Re-sends the same files (same transferId → the receiver answers with what it has and only
    /// the missing chunks travel).
    func resume(_ item: TransferItem) {
        guard let urls = item.files, let stored = item.device else { return }
        let device = devices.first { $0.id == stored.id } ?? stored
        discard(item)
        send(files: urls, to: device)
    }

    func discard(_ item: TransferItem) {
        pausedSends.removeAll { $0.id == item.id }
        transfers.removeAll { $0 === item }
    }

    private func reportLocalFailure(title: String, device: Device, message: String) {
        let item = TransferItem(direction: .send, kind: .files, peerName: device.name, title: title, session: nil)
        item.snapshot.state = .failed(message)
        transfers.insert(item, at: 0)
    }

    private func track(_ item: TransferItem) {
        transfers.insert(item, at: 0)
        if let s = item.session {
            s.onUpdate = { [weak item] snap in
                DispatchQueue.main.async { MainActor.assumeIsolated { item?.snapshot = snap } }
            }
            item.snapshot = s.snapshot()
        }
    }

    func clearFinished() {
        transfers.removeAll { $0.isFinished && !$0.isPaused }
    }

    var activeTransferCount: Int { transfers.filter { !$0.isFinished }.count }

    // MARK: Share chooser (Dock drop, Open With, Services)

    func presentShare(_ content: ShareContent) {
        pendingShare = PendingShare(content: content)
        WindowManager.shared.showMain()
    }

    // MARK: Incoming (called on main by ServerBridge)

    func incomingOffer(_ incoming: IncomingOffer, decide: @escaping (OfferDecision) -> Void) {
        let o = incoming.offer
        appLog.info("offer from \(o.senderName, privacy: .public) [\(o.senderId, privacy: .public)] files=\(o.files.count) bytes=\(o.totalSize) text=\(o.isText)")
        guard receiving else { decide(.decline(.declined)); return }
        // v1.1: the user already accepted this transfer earlier → continue without asking.
        if incoming.isResume {
            appLog.info("resuming transfer \(o.transferId ?? "", privacy: .public) (\(incoming.resumeBytes) bytes on disk)")
            autoAccepted.insert(incoming.id)
            Sounds.incoming()
            decide(.accept)
            return
        }
        if let t = trusted.first(where: { $0.id == o.senderId }), t.autoAccept, !o.senderId.isEmpty {
            if t.name != o.senderName, let i = trusted.firstIndex(of: t) { trusted[i].name = o.senderName }
            autoAccepted.insert(incoming.id)
            if !o.isText { Sounds.incoming() } // text plays the "done" sound when it lands
            decide(.accept)
            return
        }
        let p = PendingOffer(incoming: incoming, decide: decide)
        pendingOffers.append(p)
        Sounds.incoming()
        // AirDrop-style prompt: top-right, above everything, never steals focus.
        PopupCenter.shared.show(id: p.id, autoDismiss: nil) { _ in IncomingOfferPopup(pending: p) }
        NSApp.requestUserAttention(.informationalRequest)
        Notifier.shared.postOffer(p)
    }

    func respond(to p: PendingOffer, accept: Bool) {
        if accept && p.alwaysAccept && !p.offer.senderId.isEmpty {
            trust(id: p.offer.senderId, name: p.offer.senderName, platform: p.offer.platform)
        }
        p.decide(accept ? .accept : .decline(.declined))
        // Explicit decline: drop any partial data of this transfer.
        if !accept, let tid = p.offer.transferId {
            let dir = downloadDirectory
            DispatchQueue.global(qos: .utility).async { PartialStore.discard(downloadRoot: dir, transferId: tid) }
        }
        dismissOffer(p.id)
    }

    func respond(toOfferId id: UUID, accept: Bool) {
        guard let p = pendingOffers.first(where: { $0.id == id }) else { return }
        respond(to: p, accept: accept)
    }

    func offerWithdrawn(_ incoming: IncomingOffer, timedOut: Bool) {
        appLog.info("offer withdrawn timedOut=\(timedOut)")
        guard pendingOffers.contains(where: { $0.id == incoming.id }) else { return }
        dismissOffer(incoming.id)
        let who = incoming.offer.senderName
        Notifier.shared.post(title: timedOut ? "Missed a share from \(who)" : "\(who) cancelled the share",
                             body: timedOut ? "Nobody answered within 2 minutes." : "The offer was withdrawn.",
                             id: UUID().uuidString)
    }

    private func dismissOffer(_ id: UUID) {
        pendingOffers.removeAll { $0.id == id }
        PopupCenter.shared.close(id)
        Notifier.shared.remove(id: id.uuidString)
    }

    func receiveStarted(_ session: TransferSession, offer: IncomingOffer) {
        let o = offer.offer
        let title = o.files.count == 1 ? (Sanitizer.components(o.files[0].name).last ?? "file")
            : (topFolderName(o) ?? "\(o.files.count) files")
        let item = TransferItem(direction: .receive, kind: .files, peerName: o.senderName, title: title, session: session)
        track(item)
        if autoAccepted.remove(offer.id) != nil && showPopups {
            // Compact "Receiving from X…" with live progress; dismisses itself after a few seconds.
            let platform = o.platform
            PopupCenter.shared.show(id: item.id, autoDismiss: 6) { _ in ReceivingPopup(item: item, platform: platform) }
        }
    }

    private func topFolderName(_ o: Offer) -> String? {
        let tops = Set(o.files.map { Sanitizer.components($0.name) }.map { $0.count > 1 ? $0[0] : "" })
        if tops.count == 1, let t = tops.first, !t.isEmpty { return "\(t) (\(o.files.count) files)" }
        return nil
    }

    func receiveFinished(_ session: TransferSession, offer: IncomingOffer, result: Result<[URL], FerryError>) {
        appLog.info("receive finished: \(String(describing: session.snapshot().state), privacy: .public)")
        guard let item = transfers.first(where: { $0.session === session }) else { return }
        item.snapshot = session.snapshot()
        let who = offer.offer.senderName
        switch result {
        case .success(let urls):
            item.savedItems = urls
            Sounds.done()
            if showPopups {
                PopupCenter.shared.show(id: item.id, autoDismiss: 8) { h in ReceivedPopup(item: item, handle: h) }
            }
            recentReceived.removeAll { $0 === item }
            recentReceived.insert(item, at: 0)
            if recentReceived.count > 5 { recentReceived.removeLast(recentReceived.count - 5) }
            let n = offer.offer.files.count
            Notifier.shared.postReceived(title: "Received from \(who)",
                                         body: "\(n == 1 ? item.title : "\(n) files") · \(Fmt.bytes(offer.offer.totalSize))",
                                         id: item.id.uuidString)
        case .failure(let e):
            PopupCenter.shared.close(item.id)
            if case .cancelled = e { return }
            Notifier.shared.post(title: "Transfer from \(who) failed", body: e.localizedDescription, id: item.id.uuidString)
        }
    }

    func receivedText(_ text: String, offer: IncomingOffer) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        let session = TransferSession(direction: .receive, peerName: offer.offer.senderName, fileCount: 0, totalBytes: 0)
        let item = TransferItem(direction: .receive, kind: .text, peerName: offer.offer.senderName,
                                title: TextShare.isSingleURL(text) ? "Link" : "Text", session: session, text: text)
        item.snapshot.state = .done
        transfers.insert(item, at: 0)
        autoAccepted.remove(offer.id)
        Sounds.done()
        let sender = offer.offer.senderName, platform = offer.offer.platform
        if showPopups {
            PopupCenter.shared.show(id: item.id, autoDismiss: 12) { h in
                TextPopup(text: text, sender: sender, platform: platform, handle: h)
            }
        }
        Notifier.shared.post(title: "\(item.title) from \(offer.offer.senderName)",
                             body: "Copied to clipboard: \(text.prefix(140))", id: item.id.uuidString)
    }

    // MARK: Helpers

    func ensureDownloadDirectory() {
        try? FileManager.default.createDirectory(at: downloadDirectory, withIntermediateDirectories: true)
    }

    /// Touches the download folder at launch (so macOS asks for Downloads access now, not
    /// mid-transfer) and removes stale `.ferrypart` leftovers from a crash or forced quit.
    func prepareDownloadFolder() {
        let dir = downloadDirectory
        DispatchQueue.global(qos: .utility).async {
            do {
                try TransferServer.prepareDownloadDirectory(dir)
            } catch {
                appLog.error("download folder not writable: \(error.localizedDescription, privacy: .public)")
            }
            let n = DestinationResolver.removeStalePartials(in: dir)
            if n > 0 { appLog.info("removed \(n) stale partial file(s)") }
            let m = PartialStore.removeExpired(in: dir)
            if m > 0 { appLog.info("removed \(m) expired resumable transfer(s)") }
        }
    }

    /// Transfers that are still moving bytes (or waiting for the other side to accept).
    var runningSessions: [TransferSession] {
        transfers.compactMap { $0.isFinished ? nil : $0.session }
    }

    func openDownloads() {
        ensureDownloadDirectory()
        NSWorkspace.shared.open(downloadDirectory)
    }

    func reveal(_ urls: [URL]) {
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        if existing.isEmpty { openDownloads() } else { NSWorkspace.shared.activateFileViewerSelecting(existing) }
    }
}

/// Bridges core server callbacks (background threads) onto the main actor.
final class ServerBridge: TransferServerDelegate, @unchecked Sendable {
    weak var model: AppModel?
    private let dirLock = NSLock()

    @MainActor init(model: AppModel) { self.model = model }

    private func main(_ f: @escaping @MainActor (AppModel) -> Void) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                if let m = self?.model { f(m) }
            }
        }
    }

    func transferServer(_ server: TransferServer, didReceive offer: IncomingOffer,
                        decide: @escaping @Sendable (OfferDecision) -> Void) {
        main { $0.incomingOffer(offer, decide: decide) }
    }

    func transferServer(_ server: TransferServer, offerWithdrawn offer: IncomingOffer, timedOut: Bool) {
        main { $0.offerWithdrawn(offer, timedOut: timedOut) }
    }

    func transferServer(_ server: TransferServer, didStart session: TransferSession, for offer: IncomingOffer) {
        // Register synchronously so the first progress update finds the item.
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.model?.receiveStarted(session, offer: offer) }
            sem.signal()
        }
        sem.wait()
    }

    func transferServer(_ server: TransferServer, didReceiveText text: String, from offer: IncomingOffer) {
        main { $0.receivedText(text, offer: offer) }
    }

    func transferServer(_ server: TransferServer, session: TransferSession, for offer: IncomingOffer,
                        didFinish result: Result<[URL], FerryError>) {
        main { $0.receiveFinished(session, offer: offer, result: result) }
    }

    func downloadDirectory(for server: TransferServer) -> URL {
        var url = AppModel.defaultDownloadDirectory
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { if let m = self?.model { url = m.downloadDirectory } }
            sem.signal()
        }
        sem.wait()
        return url
    }
}

enum TextShare {
    static func isSingleURL(_ s: String) -> Bool { singleURL(s) != nil }

    static func singleURL(_ s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.contains(where: { $0.isWhitespace }),
              let u = URL(string: t), let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https", u.host != nil else { return nil }
        return u
    }
}
