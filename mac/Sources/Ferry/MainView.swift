import AppKit
import FerryCore
import SwiftUI

/// Main window. Layout: a pinned top area (header, banners, device toolbar) that never scrolls or
/// clips, one ScrollView for devices + transfers that takes the remaining space, and a pinned footer.
struct MainView: View {
    @EnvironmentObject var model: AppModel
    @ViewState private var showAddDevice = false
    @ViewState private var textTarget: Device?
    @ViewState private var backgroundTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            // Pinned top area.
            VStack(spacing: 10) {
                HeaderView()
                Banners()
            }
            .padding(.horizontal, 20)
            .padding(.top, 30)
            .padding(.bottom, 12)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            DevicesToolbar(addDevice: { showAddDevice = true })
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .fixedSize(horizontal: false, vertical: true)

            // Everything else scrolls.
            ScrollView {
                VStack(spacing: 0) {
                    let devices = model.devices
                    if devices.isEmpty {
                        EmptyDevicesView(addDevice: { showAddDevice = true })
                            .frame(maxWidth: .infinity, minHeight: 250)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 230), spacing: 14)], spacing: 14) {
                            ForEach(devices) { d in
                                DeviceCard(device: d, onSendText: { textTarget = d })
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                    }
                    if !model.transfers.isEmpty {
                        Divider()
                        TransfersSection()
                    }
                }
            }
            .frame(maxHeight: .infinity)
            .layoutPriority(-1)
            .overlay {
                if backgroundTargeted {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.accentColor.opacity(0.06)))
                        .overlay(Label("Drop to choose devices…", systemImage: "paperplane.fill")
                            .font(.headline).foregroundStyle(Color.accentColor))
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            // Dropping outside a card opens the device chooser (cards handle their own drops).
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                if !files.isEmpty {
                    model.presentShare(.files(files))
                } else if !urls.isEmpty {
                    model.presentShare(.text(urls.map(\.absoluteString).joined(separator: "\n")))
                }
                return !urls.isEmpty
            } isTargeted: { backgroundTargeted = $0 }

            Divider()
            FooterView()
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 420, idealWidth: 760, minHeight: 360, idealHeight: 600)
        .background(.background)
        .sheet(isPresented: $showAddDevice) { AddDeviceSheet() }
        .sheet(item: $textTarget) { d in SendTextSheet(device: d) }
        .sheet(item: $model.pendingShare) { share in ChooserSheet(share: share) }
    }
}

struct HeaderView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.identity.name)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Group {
                    if let err = model.serverError {
                        Label("Can't receive: \(err)", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    } else if model.receiving && !model.hasNetwork {
                        Text("Not on a local network · port \(String(model.listenPort))")
                    } else if model.receiving {
                        Text("Visible to nearby devices · port \(String(model.listenPort))")
                    } else {
                        Text("Receiving is off — nearby devices can't see this Mac")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            }
            // Reserve room for the name: below this the controls switch to their compact form.
            .frame(minWidth: 150, alignment: .leading)
            .layoutPriority(1)
            Spacer(minLength: 8)
            // Wide: "Receiving" label + "Send Files…"; narrow: switch only + compact button.
            ViewThatFits(in: .horizontal) {
                controls(compact: false)
                controls(compact: true)
            }
        }
    }

    private func controls(compact: Bool) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: $model.receiving) {
                Text("Receiving").font(.callout.weight(.medium))
            }
            .toggleStyle(.switch)
            .labelsHidden(compact)
            .help("Receiving \(model.receiving ? "on" : "off") — when off, this Mac is hidden and incoming shares are declined.")
            Button { FilePicker.pickAny { model.presentShare(.files($0)) } } label: {
                Label(compact ? "Send…" : "Send Files…", systemImage: "paperplane.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .help("Choose files or folders, then pick one or more devices")
        }
        .fixedSize()
    }
}

extension View {
    @ViewBuilder func labelsHidden(_ hidden: Bool) -> some View {
        if hidden { self.labelsHidden() } else { self }
    }
}

/// No-network, Local Network permission and 2.4 GHz banners.
struct Banners: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if !model.hasNetwork {
            NoNetworkBanner()
        }
        if model.localNetworkDenied {
            BannerView(icon: "lock.shield", color: .orange,
                       text: "Ferry can't see your network — Local Network access is turned off.",
                       button: "Fix") { SystemSettings.openLocalNetwork() }
        }
        if model.on24GHz && model.hasNetwork {
            BannerView(icon: "wifi.exclamationmark", color: .yellow,
                       text: "You're on 2.4 GHz Wi-Fi — use 5 GHz on both devices for much faster transfers",
                       button: nil, action: nil)
        }
    }
}

struct BannerView: View {
    let icon: String
    let color: Color
    let text: String
    let button: String?
    let action: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let button, let action {
                Button(button, action: action).controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(color.opacity(0.14)))
    }
}

struct DevicesToolbar: View {
    @EnvironmentObject var model: AppModel
    var addDevice: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text("Nearby devices")
                .font(.headline)
                .lineLimit(1)
                .layoutPriority(1)
            if model.scanning {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text("Scanning…").font(.caption).foregroundStyle(.secondary)
                }
                .fixedSize()
            }
            Spacer(minLength: 4)
            Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Scan for nearby devices again (⌘R)")
                .disabled(model.scanning)
            Button(action: addDevice) { Label("Add by IP", systemImage: "plus") }
                .help("Add a device by its IP address")
            Button { model.openDownloads() } label: { Image(systemName: "folder") }
                .help("Open \(model.downloadDirectory.path)")
            Button { WindowManager.shared.showSettings() } label: { Image(systemName: "gearshape") }
                .help("Settings")
        }
        .buttonStyle(.borderless)
        .labelStyle(AdaptiveLabelStyle())
    }
}

/// Icon + title, collapsing to icon only when the toolbar gets narrow.
struct AdaptiveLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        ViewThatFits {
            HStack(spacing: 4) { configuration.icon; configuration.title }.fixedSize()
            configuration.icon
        }
    }
}

struct FooterView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "network").foregroundStyle(.secondary)
            let ifs = model.lanInterfaces
            Text(ifs.isEmpty ? "No local network" : "This Mac: " + ifs.map { "\($0.address) (\($0.name))" }.joined(separator: " · "))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .help("Use one of these addresses with \"Add device by IP\" on the other device")
    }
}

struct EmptyDevicesView: View {
    var addDevice: () -> Void

    var body: some View {
        DeviceGuidance(style: .window, addDevice: addDevice)
    }
}

/// Continuous radar-style pulse (used while no devices are visible).
struct ScanningAnimation: View {
    var size: CGFloat = 64

    var body: some View {
        TimelineView(.animation) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            ZStack {
                ForEach(0..<3) { i in
                    let phase = (t / 2.4 + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                    Circle()
                        .stroke(Color.accentColor.opacity(0.45), lineWidth: 1.5)
                        .frame(width: size, height: size)
                        .scaleEffect(1 + 1.2 * phase)
                        .opacity(1 - phase)
                }
                Circle()
                    .fill(LinearGradient(colors: [Color(red: 0.16, green: 0.62, blue: 1.0),
                                                  Color(red: 0.42, green: 0.30, blue: 1.0)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: size, height: size)
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .accessibilityLabel("Scanning")
    }
}

// MARK: - Device card

struct DeviceCard: View {
    @EnvironmentObject var model: AppModel
    let device: Device
    var onSendText: () -> Void
    @ViewState private var targeted = false
    @ViewState private var hovering = false

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: gradient, startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 58, height: 58)
                    .shadow(color: gradient[1].opacity(0.35), radius: targeted ? 10 : 4, y: 2)
                Image(systemName: device.symbol)
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(.white)
            }
            .scaleEffect(targeted ? 1.12 : 1)
            VStack(spacing: 2) {
                // Up to two lines using the card's full width; the space is always reserved so cards
                // in a grid row keep the same height whether or not a name wraps.
                Text(device.name)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(2, reservesSpace: true)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity)
                Text(targeted ? "Drop to send" : device.platformLabel)
                    .font(.caption)
                    .foregroundStyle(targeted ? Color.accentColor : .secondary)
                    .lineLimit(1)
                Text(device.address)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack(spacing: 6) {
                Button { pickFiles() } label: { Label("Files", systemImage: "doc.on.doc") }
                Button { onSendText() } label: { Label("Text", systemImage: "text.bubble") }
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .labelStyle(AdaptiveLabelStyle())
            .opacity(hovering || targeted ? 1 : 0.0001)
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(targeted ? Color.accentColor.opacity(0.12) : Color.primary.opacity(hovering ? 0.06 : 0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(targeted ? Color.accentColor : Color.primary.opacity(0.08),
                              style: StrokeStyle(lineWidth: targeted ? 2 : 1, dash: targeted ? [6, 4] : []))
        )
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .animation(.spring(duration: 0.25), value: targeted)
        .onHover { hovering = $0 }
        .onTapGesture { pickFiles() }
        .dropDestination(for: URL.self) { urls, _ in
            handleDrop(urls)
            return true
        } isTargeted: { targeted = $0 }
        .contextMenu {
            Button("Send Files or Folders…") { pickFiles() }
            Button("Send Text or Link…") { onSendText() }
            if let s = NSPasteboard.general.string(forType: .string), !s.isEmpty {
                Button("Send Clipboard Text") { model.send(text: s, to: device) }
            }
            if device.isManual {
                Divider()
                Button("Remove Device") { model.removeManualDevice(device) }
            }
        }
        .help("Click to choose files, or drop files here to send them to \(device.name)")
    }

    private var gradient: [Color] {
        device.isManual && device.platform.isEmpty
            ? PlatformStyle.gradient("") : PlatformStyle.gradient(device.platform)
    }

    private func handleDrop(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty { model.send(files: files, to: device) }
        let links = urls.filter { !$0.isFileURL }.map(\.absoluteString)
        if !links.isEmpty { model.send(text: links.joined(separator: "\n"), to: device) }
    }

    private func pickFiles() {
        FilePicker.pick(for: device) { model.send(files: $0, to: device) }
    }
}

@MainActor
enum FilePicker {
    static func pick(for device: Device, completion: @escaping ([URL]) -> Void) {
        open(message: "Choose files or folders to send to \(device.name)", completion: completion)
    }

    /// File-first flow: choose files, then the device chooser.
    static func pickAny(completion: @escaping ([URL]) -> Void) {
        open(message: "Choose files or folders to send", completion: completion)
    }

    private static func open(message: String, completion: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.prompt = "Choose"
        panel.message = message
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { resp in
            if resp == .OK, !panel.urls.isEmpty { completion(panel.urls) }
        }
    }
}

// MARK: - Sheets

struct AddDeviceSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var address = ""
    @ViewState private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Device by IP")
                .font(.title3.weight(.semibold))
            Text("If a device doesn't appear automatically, enter the IP address shown in Ferry on that device.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("192.168.1.42 or 192.168.1.42:47000", text: $address)
                .textFieldStyle(.roundedBorder)
                .onSubmit(add)
            if invalid {
                Text("That doesn't look like an address.").font(.caption).foregroundStyle(.red)
            }
            if !model.lanInterfaces.isEmpty {
                Text("This Mac: " + model.lanInterfaces.map(\.address).joined(separator: ", "))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 340, idealWidth: 380, maxWidth: 480)
    }

    private func add() {
        if model.addManualDevice(address) { dismiss() } else { invalid = true }
    }
}

struct SendTextSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let device: Device
    @ViewState private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Send Text or Link to \(device.name)")
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 100, idealHeight: 140)
                .padding(4)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15)))
            HStack {
                Button {
                    text = NSPasteboard.general.string(forType: .string) ?? text
                } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Send") {
                    model.send(text: text, to: device)
                    dismiss()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 360, idealWidth: 460, maxWidth: 600)
    }
}

/// "Send … to…" — pick one or more devices. Used by "Send Files…", window-background drops,
/// Dock drops, Open With and Finder Services.
struct ChooserSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let share: PendingShare
    /// Set when hosted outside a sheet (menu bar popover).
    var onClose: (() -> Void)? = nil
    @ViewState private var showAdd = false
    @ViewState private var selected: Set<String> = []

    private func close() { if let onClose { onClose() } else { dismiss() } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: shareIcon)
                    .font(.system(size: 22))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Send \(share.content.summary) to…")
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if model.scanning {
                    ProgressView().controlSize(.small)
                }
                Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .disabled(model.scanning)
                    .help("Scan for nearby devices again")
            }
            let devices = model.devices
            ScrollView {
                if devices.isEmpty {
                    DeviceGuidance(style: .chooser)
                        .frame(maxWidth: .infinity, minHeight: 150)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], spacing: 10) {
                        ForEach(devices) { d in
                            let on = selected.contains(d.id)
                            VStack(spacing: 6) {
                                ZStack(alignment: .topTrailing) {
                                    Image(systemName: d.symbol)
                                        .font(.system(size: 26))
                                        .frame(width: 52, height: 52)
                                        .background(Circle().fill(Color.accentColor.opacity(on ? 0.35 : 0.15)))
                                    if on {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.white, Color.accentColor)
                                            .font(.system(size: 18))
                                            .offset(x: 6, y: -4)
                                    }
                                }
                                Text(d.name).font(.callout.weight(.medium))
                                    .multilineTextAlignment(.center)
                                    .lineLimit(2, reservesSpace: true)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity)
                                Text(d.platformLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 12)
                                .fill(on ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05)))
                            .overlay(RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(on ? Color.accentColor : .clear, lineWidth: 2))
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { send([d]) }
                            .onTapGesture { toggle(d) }
                            .help("Click to select, double-click to send to \(d.name) right away")
                        }
                    }
                    .padding(2)
                }
            }
            .frame(minHeight: 140, idealHeight: 220, maxHeight: 320)
            HStack {
                Button("Add Device by IP…") { showAdd = true }
                    .buttonStyle(.borderless)
                Spacer()
                Button("Cancel") { close() }
                    .keyboardShortcut(.cancelAction)
                Button(selected.count > 1 ? "Send to \(selected.count) Devices" : "Send") {
                    send(model.devices.filter { selected.contains($0.id) })
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(model.devices.allSatisfy { !selected.contains($0.id) })
            }
        }
        .padding(20)
        .frame(minWidth: 380, idealWidth: 480, maxWidth: 640)
        .sheet(isPresented: $showAdd) { AddDeviceSheet() }
        .onAppear {
            // One device nearby: preselect it (still needs one click on Send).
            if model.devices.count == 1, let d = model.devices.first { selected = [d.id] }
        }
    }

    private func toggle(_ d: Device) {
        if selected.contains(d.id) { selected.remove(d.id) } else { selected.insert(d.id) }
    }

    private func send(_ devices: [Device]) {
        guard !devices.isEmpty else { return }
        model.send(share.content, to: devices)
        close()
    }

    private var shareIcon: String {
        switch share.content {
        case .files: return "doc.on.doc.fill"
        case .text(let t): return TextShare.isSingleURL(t) ? "link" : "text.bubble.fill"
        }
    }

    private var detail: String {
        switch share.content {
        case .files(let urls):
            return urls.prefix(3).map(\.lastPathComponent).joined(separator: ", ") + (urls.count > 3 ? ", …" : "")
        case .text(let t):
            return String(t.prefix(120))
        }
    }
}

enum SystemSettings {
    /// System Settings → Wi-Fi (macOS 13+ pane id; present through macOS 27), else Network.
    /// `NSWorkspace.open` reports success for any x-apple.systempreferences URL, so the order
    /// matters: the Wi-Fi pane first, then the Network pane, then the legacy id.
    static func openWiFi() {
        for s in ["x-apple.systempreferences:com.apple.wifi-settings-extension",
                  "x-apple.systempreferences:com.apple.Network-Settings.extension",
                  "x-apple.systempreferences:com.apple.preference.network"] {
            if let u = URL(string: s), NSWorkspace.shared.open(u) { return }
        }
    }

    /// Privacy & Security → Local Network.
    static func openLocalNetwork() {
        for s in ["x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork",
                  "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_LocalNetwork",
                  "x-apple.systempreferences:com.apple.preference.security"] {
            if let u = URL(string: s), NSWorkspace.shared.open(u) { return }
        }
    }

    static func openPrivacySecurity() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security") { NSWorkspace.shared.open(u) }
    }

    static func openNotifications() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") { NSWorkspace.shared.open(u) }
    }

    static func openFirewall() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Firewall") { NSWorkspace.shared.open(u) }
    }
}
