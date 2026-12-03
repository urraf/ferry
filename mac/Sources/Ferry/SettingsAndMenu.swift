import AppKit
import FerryCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                box("This Mac") {
                    row("Device name") {
                        TextField("", text: $model.deviceName, prompt: Text(Host.current().localizedName ?? "My Mac"))
                            .textFieldStyle(.roundedBorder)
                    }
                    Toggle("Receiving", isOn: $model.receiving)
                    row("Port") { Text(model.listenPort == 0 ? "—" : String(model.listenPort)).foregroundStyle(.secondary) }
                    row("Device ID") {
                        Text(model.deviceId).font(.caption.monospaced()).textSelection(.enabled)
                            .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    }
                    if !model.localInterfaces.isEmpty {
                        row("IP addresses") {
                            Text(model.localInterfaces.map { "\($0.address) (\($0.name))" }.joined(separator: ", "))
                                .font(.callout.monospacedDigit()).textSelection(.enabled).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                box("Popups & sounds") {
                    Toggle("Play sounds", isOn: $model.playSounds)
                    Toggle("Show popups (receiving, received, text)", isOn: $model.showPopups)
                    note("Incoming offers always show an Accept / Decline popup. Notifications follow Focus / Do Not Disturb.")
                }
                box("Menu bar & Dock") {
                    Toggle("Show in menu bar", isOn: $model.showInMenuBar)
                    Toggle("Show Dock icon", isOn: $model.showDockIcon)
                    Toggle("Open at login", isOn: Binding(get: { model.openAtLogin }, set: { model.openAtLogin = $0 }))
                    if !model.openAtLoginStatus.isEmpty { note(model.openAtLoginStatus) }
                    note("Closing the window keeps Ferry running in the menu bar, ready to receive.")
                }
                box("Downloads") {
                    HStack {
                        Text(model.downloadDirectory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Choose…", action: chooseFolder)
                        Button { model.openDownloads() } label: { Image(systemName: "arrow.right.circle") }
                            .buttonStyle(.borderless)
                            .help("Show in Finder")
                    }
                    if model.downloadDirectory != AppModel.defaultDownloadDirectory {
                        Button("Reset to ~/Downloads/Ferry") { model.downloadDirectory = AppModel.defaultDownloadDirectory }
                    }
                }
                box("Trusted devices") {
                    if model.trusted.isEmpty {
                        note("No trusted devices yet. Tick “Always accept from this device” when accepting a share.")
                    } else {
                        ForEach($model.trusted) { $t in
                            HStack {
                                Image(systemName: PlatformStyle.symbol(t.platform))
                                    .frame(width: 20)
                                VStack(alignment: .leading) {
                                    Text(t.name).lineLimit(1).truncationMode(.tail)
                                    Text(t.id).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Spacer(minLength: 4)
                                Toggle("Auto-accept", isOn: $t.autoAccept)
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                Button(role: .destructive) { model.removeTrusted(t) } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless)
                                    .help("Forget this device")
                            }
                        }
                    }
                    note("Shares from trusted devices with auto-accept on are received without asking.")
                }
            }
            .padding(20)
        }
        .frame(minWidth: 420, idealWidth: 520, minHeight: 360, idealHeight: 640)
        .onAppear { model.refreshLoginStatus() }
    }

    private func box<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
        } label: {
            Text(title).font(.headline)
        }
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).frame(width: 100, alignment: .leading)
            content()
        }
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.allowsMultipleSelection = false
        p.prompt = "Use Folder"
        p.directoryURL = model.downloadDirectory
        if p.runModal() == .OK, let u = p.url { model.downloadDirectory = u }
    }
}

