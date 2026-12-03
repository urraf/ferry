import AppKit
import FerryCore
import SwiftUI

/// Ferry's menu bar item: click → control-center popover; drop files on it → device chooser.
/// The icon is a template image (adapts to light/dark menu bars) showing live status:
/// progress ring + arrow while transferring, a dot while an offer waits, a checkmark when done.
@MainActor
final class StatusBarController: NSObject, NSWindowDelegate, NSDraggingDestination {
    static let shared = StatusBarController()

    private var item: NSStatusItem?
    private let popover = NSPopover()
    private var timer: Timer?
    private var doneUntil: Date?
    private var seenDone = Set<UUID>()
    private var lastIconKey = ""
    private var dragging = false

    func setup() {
        popover.behavior = .transient
        popover.animates = true
        setVisible(AppModel.shared.showInMenuBar)
        // Seed "already finished" so restored items don't flash a checkmark at launch.
        seenDone = Set(AppModel.shared.transfers.filter(\.isFinished).map(\.id))
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated { StatusBarController.shared.updateIcon() }
        }
    }

    func setVisible(_ on: Bool) {
        if on, item == nil {
            let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            it.autosaveName = LaunchOptions.isTestInstance ? "FerryTestStatusItem" : "FerryStatusItem"
            if let b = it.button {
                b.target = self
                b.action = #selector(togglePopover(_:))
                b.toolTip = LaunchOptions.isTestInstance ? "Ferry (TEST instance)" : "Ferry — click to send, or drop files here"
                b.setAccessibilityLabel("Ferry")
                // NSWindow forwards dragging-destination messages to its delegate.
                b.window?.registerForDraggedTypes([.fileURL, .URL])
                b.window?.delegate = self
            }
            item = it
            lastIconKey = ""
            updateIcon()
        } else if !on, let it = item {
            popover.performClose(nil)
            NSStatusBar.system.removeStatusItem(it)
            item = nil
        }
    }

    var isVisible: Bool { item != nil }

    // MARK: Popover

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown { popover.performClose(nil) } else { showMain() }
    }

    func showMain() {
        show(MenuBarView(close: { [weak self] in self?.popover.performClose(nil) }))
    }

    /// Device chooser in the popover (drop on the icon, or "Send Files…" from the popover).
    func showChooser(_ content: ShareContent) {
        let share = PendingShare(content: content)
        show(ChooserSheet(share: share, onClose: { [weak self] in self?.popover.performClose(nil) }))
    }

    private func show<V: View>(_ view: V) {
        guard let b = item?.button else {
            // Menu bar item hidden: fall back to the window.
            WindowManager.shared.showMain()
            return
        }
        let host = NSHostingController(rootView: view.environmentObject(AppModel.shared))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        if !popover.isShown {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        }
        popover.contentViewController?.view.window?.makeKey()
    }

    // MARK: Drag & drop onto the icon

    private func urls(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
    }

    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !urls(sender).isEmpty else { return [] }
        dragging = true
        item?.button?.highlight(true)
        updateIcon()
        return .copy
    }

    func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        urls(sender).isEmpty ? [] : .copy
    }

    func draggingExited(_ sender: NSDraggingInfo?) {
        dragging = false
        item?.button?.highlight(false)
        updateIcon()
    }

    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let all = urls(sender)
        dragging = false
        item?.button?.highlight(false)
        let files = all.filter(\.isFileURL)
        if !files.isEmpty {
            showChooser(.files(files))
        } else if !all.isEmpty {
            showChooser(.text(all.map(\.absoluteString).joined(separator: "\n")))
        }
        return !all.isEmpty
    }

    // MARK: Icon

    private func updateIcon() {
        guard let b = item?.button else { return }
        let model = AppModel.shared
        let active = model.transfers.filter { !$0.isFinished && $0.kind == .files }
        for t in model.transfers where t.snapshot.state == .done && !seenDone.contains(t.id) {
            seenDone.insert(t.id)
            doneUntil = Date().addingTimeInterval(2.5)
        }
        let pending = !model.pendingOffers.isEmpty
        var key: String
        var fraction: Double = 0
        var receiving = false
        if dragging {
            key = "drop"
        } else if !active.isEmpty {
            let total = active.reduce(Int64(0)) { $0 + $1.snapshot.totalBytes }
            let done = active.reduce(Int64(0)) { $0 + $1.snapshot.bytesDone }
            fraction = total > 0 ? Double(done) / Double(total) : 0
            receiving = active.allSatisfy { $0.direction == .receive }
            key = "busy-\(receiving)-\(Int(fraction * 40))"
        } else if let d = doneUntil, d > Date() {
            key = "done"
        } else {
            key = "idle"
        }
        if pending { key += "-dot" }
        guard key != lastIconKey else { return }
        lastIconKey = key
        b.image = Self.icon(key: key, fraction: fraction, receiving: receiving, dot: pending)
    }

    static func icon(key: String, fraction: Double, receiving: Bool, dot: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            func symbol(_ name: String, _ pt: CGFloat, weight: NSFont.Weight = .semibold) {
                let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: weight)
                guard let s = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                    .withSymbolConfiguration(cfg) else { return }
                let r = NSRect(x: rect.midX - s.size.width / 2, y: rect.midY - s.size.height / 2,
                               width: s.size.width, height: s.size.height)
                s.draw(in: r)
            }
            if key.hasPrefix("busy") {
                // Track + progress ring drawn into the template image.
                let ringRect = rect.insetBy(dx: 1.5, dy: 1.5)
                let track = NSBezierPath(ovalIn: ringRect)
                track.lineWidth = 1.6
                NSColor.black.withAlphaComponent(0.3).setStroke()
                track.stroke()
                let arc = NSBezierPath()
                arc.appendArc(withCenter: NSPoint(x: rect.midX, y: rect.midY), radius: ringRect.width / 2,
                              startAngle: 90, endAngle: 90 - 360 * CGFloat(max(0.03, min(1, fraction))), clockwise: true)
                arc.lineWidth = 2
                arc.lineCapStyle = .round
                NSColor.black.setStroke()
                arc.stroke()
                symbol(receiving ? "arrow.down" : "arrow.up", 8, weight: .bold)
            } else if key.hasPrefix("done") {
                symbol("checkmark.circle.fill", 15)
            } else if key.hasPrefix("drop") {
                symbol("tray.and.arrow.down.fill", 14)
            } else {
                symbol("paperplane.fill", 14)
            }
            if dot {
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - 6.5, y: rect.maxY - 6.5, width: 6.5, height: 6.5)).fill()
            }
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Ferry"
        return img
    }
}

// MARK: - Popover content

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The menu bar control center.
struct MenuBarView: View {
    @EnvironmentObject var model: AppModel
    var close: () -> Void = {}
    @ViewState private var contentHeight: CGFloat = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(LaunchOptions.isTestInstance ? "Ferry (TEST)" : "Ferry").font(.headline)
                    Text(model.identity.name).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 4)
                Toggle(isOn: $model.receiving) { Text("Receiving").font(.caption) }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .fixedSize()
            }
            .padding(12)
            Divider()
            ScrollView {
                content
                    .background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: g.size.height) })
            }
            .frame(height: min(max(contentHeight, 80), maxScrollHeight))
            .onPreferenceChange(HeightKey.self) { contentHeight = $0 }
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                MenuButton(title: "Open Ferry Window", icon: "macwindow") { close(); WindowManager.shared.showMain() }
                MenuButton(title: "Settings…", icon: "gearshape") { close(); WindowManager.shared.showSettings() }
                MenuButton(title: "Open Downloads Folder", icon: "folder") { close(); model.openDownloads() }
                Divider().padding(.vertical, 4)
                MenuButton(title: "Quit Ferry", icon: "power") { NSApp.terminate(nil) }
            }
            .padding(6)
        }
        .frame(width: 320)
    }

    private var maxScrollHeight: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 800
        return max(200, min(460, screen - 260))
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !model.hasNetwork {
                NoNetworkBanner(compact: true)
                    .padding(.horizontal, 10).padding(.top, 10)
            }
            if model.on24GHz && model.hasNetwork {
                Label("2.4 GHz Wi-Fi — use 5 GHz for faster transfers", systemImage: "wifi.exclamationmark")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.top, 8)
            }
            if model.localNetworkDenied {
                HStack {
                    Label("Local Network access is off", systemImage: "lock.shield").font(.caption)
                    Spacer()
                    Button("Fix") { SystemSettings.openLocalNetwork() }.controlSize(.mini)
                }
                .padding(.horizontal, 12).padding(.top, 8)
            }
            HStack(spacing: 6) {
                Text("NEARBY DEVICES")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                if model.scanning {
                    ProgressView().controlSize(.mini)
                    Text("Scanning…").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .disabled(model.scanning)
                    .help("Refresh (⌘R)")
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            let devices = model.devices
            if devices.isEmpty {
                DeviceGuidance(style: .menu)
            } else {
                VStack(spacing: 2) {
                    ForEach(devices) { d in MenuDeviceRow(device: d, close: close) }
                }
                .padding(6)
            }
            Button {
                close()
                FilePicker.pickAny { StatusBarController.shared.showChooser(.files($0)) }
            } label: {
                Label("Send Files…", systemImage: "paperplane.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            let active = model.transfers.filter { !$0.isFinished || $0.isPaused }
            if !active.isEmpty {
                Divider()
                Text("TRANSFERS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.top, 8)
                VStack(spacing: 6) {
                    ForEach(active.prefix(6)) { t in TransferRow(item: t, compact: true) }
                }
                .padding(8)
            }
            let recent = model.recentReceived
            if !recent.isEmpty {
                Divider()
                Text("RECENTLY RECEIVED").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.top, 8)
                VStack(spacing: 2) {
                    ForEach(recent) { t in RecentRow(item: t) }
                }
                .padding(6)
            }
        }
    }
}

struct RecentRow: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var item: TransferItem

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 0) {
                Text(item.title).font(.callout).lineLimit(1).truncationMode(.middle)
                Text("from \(item.peerName) · \(Fmt.bytes(item.snapshot.totalBytes))")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if item.savedItems.count == 1, let u = item.savedItems.first {
                Button { NSWorkspace.shared.open(u) } label: { Image(systemName: "arrow.up.forward.square") }
                    .buttonStyle(.borderless).help("Open")
            }
            Button { model.reveal(item.savedItems) } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.borderless).help("Show in Finder")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
    }
}

struct MenuDeviceRow: View {
    @EnvironmentObject var model: AppModel
    let device: Device
    var close: () -> Void = {}
    @ViewState private var hovering = false
    @ViewState private var targeted = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: device.symbol)
                .font(.system(size: 15))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Circle().fill(LinearGradient(colors: PlatformStyle.gradient(device.platform),
                                                         startPoint: .topLeading, endPoint: .bottomTrailing)))
            VStack(alignment: .leading, spacing: 0) {
                Text(device.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(targeted ? "Drop to send" : device.platformLabel).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if hovering {
                Button {
                    if let s = NSPasteboard.general.string(forType: .string), !s.isEmpty {
                        model.send(text: s, to: device)
                    }
                } label: { Image(systemName: "doc.on.clipboard") }
                    .buttonStyle(.borderless)
                    .help("Send clipboard text")
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(targeted ? Color.accentColor.opacity(0.2) : (hovering ? Color.primary.opacity(0.08) : .clear)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture {
            close()
            FilePicker.pick(for: device) { model.send(files: $0, to: device) }
        }
        .help("Click to choose files for \(device.name)")
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            if !files.isEmpty { model.send(files: files, to: device) }
            let links = urls.filter { !$0.isFileURL }.map(\.absoluteString)
            if !links.isEmpty { model.send(text: links.joined(separator: "\n"), to: device) }
            return true
        } isTargeted: { targeted = $0 }
    }
}

struct MenuButton: View {
    let title: String
    let icon: String
    let action: () -> Void
    @ViewState private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon).frame(width: 18)
                Text(title)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? Color.accentColor.opacity(0.85) : .clear))
            .foregroundStyle(hovering ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
