import AppKit
import FerryCore
import QuickLookThumbnailing
import SwiftUI

// MARK: - Sounds

@MainActor
enum Sounds {
    private static var playing: [NSSound] = []

    static func incoming() { play("ferry_incoming") }
    static func done() { play("ferry_done") }
    /// Send finished: subtle.
    static func sent() { play("ferry_done", volume: 0.35) }

    private static func play(_ name: String, volume: Float = 1) {
        guard AppModel.shared.playSounds else { return }
        let sound: NSSound?
        if let url = Bundle.main.url(forResource: name, withExtension: "wav") {
            sound = NSSound(contentsOf: url, byReference: true)
        } else {
            sound = NSSound(named: "Glass") // running outside the app bundle (swift run)
        }
        guard let s = sound else { return }
        s.volume = volume
        playing.removeAll { !$0.isPlaying }
        playing.append(s)
        s.play()
    }
}

// MARK: - Popup panels (top-right, non-activating, all Spaces)

/// Lets popup content pause its auto-dismiss timer on hover and close itself.
@MainActor
final class PopupHandle: ObservableObject {
    let id: UUID
    var hovering = false
    var close: () -> Void = {}
    init(id: UUID) { self.id = id }
}

/// Borderless floating panel that can take clicks without activating Ferry.
final class PopupPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// AirDrop-style popups stacked at the top-right of the active screen.
@MainActor
final class PopupCenter {
    static let shared = PopupCenter()
    static let width: CGFloat = 360

    private struct Entry {
        let panel: PopupPanel
        let handle: PopupHandle
        var remaining: TimeInterval?
    }
    private var entries: [UUID: Entry] = [:]
    private var order: [UUID] = []
    private var timer: Timer?

    func show<V: View>(id: UUID, autoDismiss: TimeInterval?, @ViewBuilder content: (PopupHandle) -> V) {
        close(id, animated: false)
        let handle = PopupHandle(id: id)
        handle.close = { [weak self] in self?.close(id) }
        let root = PopupChrome(handle: handle) { content(handle) }
            .environmentObject(AppModel.shared)
        let host = NSHostingView(rootView: root)
        let size = host.fittingSize
        let p = PopupPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: max(60, size.height)),
                           styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                           backing: .buffered, defer: false)
        p.contentView = host
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.animationBehavior = .none
        entries[id] = Entry(panel: p, handle: handle, remaining: autoDismiss)
        order.append(id)
        layout(newId: id)
        startTimer()
    }

    func isShowing(_ id: UUID) -> Bool { entries[id] != nil }

    func close(_ id: UUID, animated: Bool = true) {
        guard let e = entries.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.2
                e.panel.animator().alphaValue = 0
                var f = e.panel.frame
                f.origin.x += 30
                e.panel.animator().setFrame(f, display: true)
            }, completionHandler: {
                MainActor.assumeIsolated { e.panel.orderOut(nil); e.panel.close() }
            })
        } else {
            e.panel.orderOut(nil)
            e.panel.close()
        }
        layout(newId: nil)
    }

    /// Screen the user is looking at: the one with the mouse pointer.
    private var activeScreen: NSScreen? {
        let m = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(m, $0.frame, false) } ?? NSScreen.main
    }

    private func layout(newId: UUID?) {
        guard let screen = activeScreen else { return }
        let vf = screen.visibleFrame
        var top = vf.maxY - 10
        for id in order {
            guard let e = entries[id] else { continue }
            // Re-measure (content such as progress may have changed height).
            let h = max(60, (e.panel.contentView?.fittingSize.height ?? e.panel.frame.height))
            let target = NSRect(x: vf.maxX - Self.width - 12, y: top - h, width: Self.width, height: h)
            top -= h + 10
            if id == newId {
                // Slide in from the right + fade.
                e.panel.setFrame(target.offsetBy(dx: 40, dy: 0), display: false)
                e.panel.alphaValue = 0
                e.panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.28
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    e.panel.animator().setFrame(target, display: true)
                    e.panel.animator().alphaValue = 1
                }
            } else if e.panel.frame != target {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.2
                    e.panel.animator().setFrame(target, display: true)
                }
            }
        }
    }

    func relayout() { layout(newId: nil) }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated { PopupCenter.shared.tick() }
        }
    }

    private func tick() {
        for id in order {
            guard var e = entries[id], let r = e.remaining else { continue }
            if e.handle.hovering { continue }
            e.remaining = r - 0.25
            entries[id] = e
            if r - 0.25 <= 0 { close(id) }
        }
        if entries.isEmpty { timer?.invalidate(); timer = nil }
    }
}

/// Rounded material card with a close button; tracks hover for the auto-dismiss timer.
struct PopupChrome<Content: View>: View {
    @ObservedObject var handle: PopupHandle
    @ViewBuilder var content: Content
    @ViewState private var hover = false

    var body: some View {
        content
            .padding(14)
            .frame(width: PopupCenter.width, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
            .overlay(alignment: .topLeading) {
                if hover {
                    Button { handle.close() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary, .regularMaterial)
                    }
                    .buttonStyle(.plain)
                    .offset(x: -5, y: -5)
                    .help("Close")
                }
            }
            .onHover { h in
                hover = h
                handle.hovering = h
            }
    }
}

/// Accent-filled button that stays blue in a non-key, non-activating panel
/// (`.borderedProminent` turns gray there).
struct PopupPrimaryButtonStyle: ButtonStyle {
    var small = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(small ? .callout.weight(.medium) : .body.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, small ? 10 : 14)
            .padding(.vertical, small ? 3 : 5)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.accentColor.opacity(configuration.isPressed ? 0.75 : 1)))
            .contentShape(Rectangle())
    }
}

struct PeerAvatar: View {
    let platform: String
    var size: CGFloat = 44

    var body: some View {
        Image(systemName: PlatformStyle.symbol(platform))
            .font(.system(size: size * 0.45, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(LinearGradient(
                colors: PlatformStyle.gradient(platform),
                startPoint: .topLeading, endPoint: .bottomTrailing)))
    }
}

// MARK: - Popup contents

/// "Pixel 9 wants to send you 3 files · 24 MB" with Decline / Accept.
struct IncomingOfferPopup: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var pending: PendingOffer

    var body: some View {
        let o = pending.offer
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                PeerAvatar(platform: o.platform)
                VStack(alignment: .leading, spacing: 1) {
                    Text(o.senderName).font(.headline).lineLimit(1).truncationMode(.tail)
                    Text(OfferText.headline(o)).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            if o.isText {
                Text(o.text ?? "")
                    .font(.callout)
                    .lineLimit(4)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(o.files.prefix(3).enumerated()), id: \.offset) { _, f in
                        HStack(spacing: 6) {
                            Image(systemName: "doc").foregroundStyle(.secondary)
                            Text(f.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(Fmt.bytes(f.size)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .font(.caption)
                    }
                    if o.files.count > 3 {
                        Text("and \(o.files.count - 3) more…").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Toggle("Always accept from this device", isOn: $pending.alwaysAccept)
                .font(.caption)
                .controlSize(.small)
                .disabled(o.senderId.isEmpty)
            HStack {
                Spacer()
                Button("Decline") { model.respond(to: pending, accept: false) }
                Button("Accept") { model.respond(to: pending, accept: true) }
                    .buttonStyle(PopupPrimaryButtonStyle())
            }
        }
    }
}

enum OfferText {
    static func headline(_ o: Offer) -> String {
        if o.isText { return TextShare.isSingleURL(o.text ?? "") ? "wants to send you a link" : "wants to send you text" }
        let n = o.files.count
        return "wants to send you \(n == 1 ? "a file" : "\(n) files") · \(Fmt.bytes(o.totalSize))"
    }
}

/// Compact live progress for an auto-accepted (trusted / resumed) receive.
struct ReceivingPopup: View {
    @ObservedObject var item: TransferItem
    let platform: String

    var body: some View {
        HStack(spacing: 10) {
            PeerAvatar(platform: platform, size: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.snapshot.isResume ? "Resuming from \(item.peerName)…" : "Receiving from \(item.peerName)…")
                    .font(.headline).lineLimit(1).truncationMode(.tail)
                Text(item.title).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                ProgressView(value: item.snapshot.fraction).controlSize(.small)
                Text(TransferStatus.text(item)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

/// "Received 3 files from Pixel" with a thumbnail, Open and Show in Finder.
struct ReceivedPopup: View {
    @EnvironmentObject var model: AppModel
    let item: TransferItem
    let handle: PopupHandle
    @ViewState private var thumb: NSImage?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if let t = thumb {
                    Image(nsImage: t).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "doc.fill").font(.system(size: 30)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(headline).font(.headline).lineLimit(2)
                Text(item.title).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                HStack {
                    Spacer()
                    if let single = singleFile {
                        Button("Open") { NSWorkspace.shared.open(single); handle.close() }
                    }
                    Button("Show in Finder") { model.reveal(item.savedItems); handle.close() }
                        .buttonStyle(PopupPrimaryButtonStyle(small: true))
                }
                .controlSize(.small)
            }
        }
        .task { thumb = await Thumbnail.make(for: firstFile) }
    }

    private var headline: String {
        let n = item.session?.fileCount ?? 1
        return "Received \(n == 1 ? "1 file" : "\(n) files") from \(item.peerName)"
    }

    private var singleFile: URL? {
        guard item.savedItems.count == 1, let u = item.savedItems.first else { return nil }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) && !isDir.boolValue ? u : nil
    }

    /// First image/video (or any file) for the thumbnail.
    private var firstFile: URL? {
        var files: [URL] = []
        for u in item.savedItems {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: nil)
                while let f = e?.nextObject() as? URL, files.count < 50 { files.append(f) }
            } else {
                files.append(u)
            }
        }
        let media = files.first { ["jpg", "jpeg", "png", "heic", "gif", "webp", "mp4", "mov", "m4v"].contains($0.pathExtension.lowercased()) }
        return media ?? files.first
    }
}

enum Thumbnail {
    static func make(for url: URL?) async -> NSImage? {
        guard let url else { return nil }
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 112, height: 112),
                                               scale: NSScreen.main?.backingScaleFactor ?? 2,
                                               representationTypes: .thumbnail)
        if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) {
            return rep.nsImage
        }
        return await MainActor.run { NSWorkspace.shared.icon(forFile: url.path) }
    }
}

/// Received text/link (already on the clipboard).
struct TextPopup: View {
    let text: String
    let sender: String
    let platform: String
    let handle: PopupHandle

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                PeerAvatar(platform: platform, size: 36)
                VStack(alignment: .leading, spacing: 1) {
                    Text(TextShare.isSingleURL(text) ? "Link from \(sender)" : "Text from \(sender)")
                        .font(.headline).lineLimit(1)
                    Text("Copied to clipboard").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(text)
                .font(.callout)
                .lineLimit(5)
                .truncationMode(.tail)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            HStack {
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                if let url = TextShare.singleURL(text) {
                    Button("Open") { NSWorkspace.shared.open(url); handle.close() }
                        .buttonStyle(PopupPrimaryButtonStyle(small: true))
                }
            }
            .controlSize(.small)
        }
    }
}
