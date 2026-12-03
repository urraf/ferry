import AppKit
import FerryCore
import SwiftUI

/// PROTOCOL.md "Network-state guidance": what to tell the user when there is no local network,
/// or a network but nobody else on it.
enum NetworkText {
    static let noNetworkTitle = "Not connected to Wi-Fi."
    static let noNetworkBody = "Connect both devices to the same Wi-Fi, or join your phone's hotspot. No internet needed."
    static let noPeersHint = "Make sure the other device has Ferry open and is on the same Wi-Fi or hotspot"

    /// "Wi-Fi" with a non-breaking hyphen, so centred text never wraps as "Wi-" / "Fi".
    static func display(_ s: String) -> String { s.replacingOccurrences(of: "Wi-Fi", with: "Wi\u{2011}Fi") }

    /// "192.168.1.12" (or "192.168.1.12:47123" when not on the default port) for Add by IP.
    @MainActor static func addresses(_ model: AppModel) -> String {
        let port = model.listenPort
        let suffix = port == 0 || port == FerryProtocol.tcpPort ? "" : ":\(port)"
        return model.lanInterfaces.map { $0.address + suffix }.joined(separator: ", ")
    }
}

/// Prominent "Not connected to Wi-Fi" banner (main window and menu bar panel).
struct NoNetworkBanner: View {
    var compact = false

    var body: some View {
        HStack(alignment: .top, spacing: compact ? 8 : 12) {
            Image(systemName: "wifi.slash")
                .font(.system(size: compact ? 16 : 22, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: compact ? 30 : 40, height: compact ? 30 : 40)
                .background(Circle().fill(Color.orange.gradient))
            VStack(alignment: .leading, spacing: compact ? 4 : 6) {
                Text(NetworkText.noNetworkTitle)
                    .font(compact ? .callout.weight(.semibold) : .headline)
                Text(NetworkText.display(NetworkText.noNetworkBody))
                    .font(compact ? .caption : .callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button { SystemSettings.openWiFi() } label: {
                    Label("Open Wi-Fi Settings", systemImage: "wifi")
                }
                .controlSize(compact ? .small : .regular)
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(compact ? 10 : 12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.orange.opacity(0.45)))
        .accessibilityElement(children: .combine)
    }
}

/// What to show instead of an empty device list: no network / nobody found yet / scanning.
struct DeviceGuidance: View {
    enum Style { case window, chooser, menu }

    @EnvironmentObject var model: AppModel
    let style: Style
    var addDevice: (() -> Void)? = nil

    var body: some View {
        if style == .menu {
            HStack(alignment: .top, spacing: 10) {
                icon(size: 22).frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.callout.weight(.semibold))
                    Text(NetworkText.display(message)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    addressLine
                }
            }
            .padding(12)
        } else {
            VStack(spacing: style == .window ? 12 : 8) {
                icon(size: style == .window ? 64 : 40)
                    .frame(height: style == .window ? 140 : 90)
                Text(title)
                    .font(style == .window ? .title3.weight(.semibold) : .headline)
                Text(NetworkText.display(message))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                addressLine
                if !model.hasNetwork && style == .chooser {
                    Button { SystemSettings.openWiFi() } label: { Label("Open Wi-Fi Settings", systemImage: "wifi") }
                }
                if let addDevice, model.hasNetwork {
                    Button("Add Device by IP…", action: addDevice).padding(.top, 2)
                }
            }
            .padding()
        }
    }

    private enum Mode { case noNetwork, noPeers, scanning }

    private var mode: Mode {
        if !model.hasNetwork { return .noNetwork }
        return model.showNoPeersHint ? .noPeers : .scanning
    }

    @ViewBuilder private func icon(size: CGFloat) -> some View {
        if mode == .noNetwork {
            Image(systemName: "wifi.slash")
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.orange.gradient))
        } else {
            ScanningAnimation(size: size)
        }
    }

    private var title: String {
        switch mode {
        case .noNetwork: return style == .chooser ? NetworkText.noNetworkTitle : "Waiting for a network…"
        case .noPeers: return "No devices found yet"
        case .scanning: return "Looking for nearby devices…"
        }
    }

    private var message: String {
        switch mode {
        case .noNetwork:
            return style == .chooser
                ? NetworkText.noNetworkBody
                : "Nearby devices will appear here as soon as this Mac joins Wi-Fi or a hotspot."
        case .noPeers:
            return NetworkText.noPeersHint + "."
        case .scanning:
            return style == .window
                ? "Open Ferry on your phone on the same Wi-Fi or hotspot.\nIt will show up here automatically."
                : "Open Ferry on the other device, on the same Wi-Fi or hotspot."
        }
    }

    /// "This Mac: 192.168.1.12" — shown with the hint so Add by IP is easy on the other device.
    @ViewBuilder private var addressLine: some View {
        let addrs = NetworkText.addresses(model)
        if mode == .noPeers, !addrs.isEmpty {
            Text("Or add this Mac by IP on the other device: \(addrs)")
                .font((style == .menu ? Font.caption : Font.callout).monospacedDigit())
                .foregroundStyle(.primary.opacity(0.8))
                .multilineTextAlignment(style == .menu ? .leading : .center)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
