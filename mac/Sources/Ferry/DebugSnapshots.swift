import AppKit
import FerryCore
import SwiftUI

/// `--snapshot DIR` (debug/test only): renders Ferry's own windows to PNG files so the layout can be
/// checked without Screen Recording permission. Sequence: main window at minimum / medium / large
/// size, the menu bar popover, the device chooser, setup guide and share window; afterwards every
/// popup panel that appears is saved as `popup-N.png` (drive offers with a headless sender).
/// `--snapshot-delay S` waits S seconds (default 2.5) before the first shot.
@MainActor
enum DebugSnapshots {
    static var dir: URL? = LaunchOptions.value("--snapshot").map { URL(fileURLWithPath: $0, isDirectory: true) }
    private static var popupCount = 0
    private static var savedPopups = Set<ObjectIdentifier>()

    static func startIfRequested() {
        guard let dir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Task { @MainActor in
            // --snapshot-delay S: wait longer first (e.g. 12 s for the "no peers found" hint).
            let delay = LaunchOptions.value("--snapshot-delay").flatMap(Double.init) ?? 2.5
            try? await Task.sleep(for: .seconds(delay))
            for (w, h) in [(420.0, 360.0), (700.0, 520.0), (1200.0, 820.0), (300.0, 200.0)] {
                resizeMain(w, h)
                try? await Task.sleep(for: .seconds(0.8))
                if let win = mainWindow { save(win, "main-\(Int(w))x\(Int(h))") }
            }
            resizeMain(700, 520)
            StatusBarController.shared.showMain()
            try? await Task.sleep(for: .seconds(1))
            if let w = popoverWindow { save(w, "popover") }
            let sample = [URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"),
                          URL(fileURLWithPath: "/etc/hosts")]
            StatusBarController.shared.showChooser(.files(sample))
            try? await Task.sleep(for: .seconds(1))
            if let w = popoverWindow { save(w, "popover-chooser") }
            NSApp.windows.first { String(describing: type(of: $0)).contains("Popover") }?.close()
            AppModel.shared.presentShare(.files(sample))
            try? await Task.sleep(for: .seconds(1))
            if let s = mainWindow?.attachedSheet { save(s, "sheet-chooser") }
            mainWindow?.attachedSheet.map { mainWindow?.endSheet($0) }
            AppModel.shared.pendingShare = nil
            WindowManager.shared.showSetupGuide()
            try? await Task.sleep(for: .seconds(1))
            if let w = NSApp.windows.first(where: { $0.title == "Ferry Setup Guide" && $0.isVisible }) {
                save(w, "setup-guide")
                w.setContentSize(NSSize(width: 520, height: 1060))
                try? await Task.sleep(for: .seconds(0.6))
                save(w, "setup-guide-tall")
                w.setContentSize(NSSize(width: 420, height: 360))
                try? await Task.sleep(for: .seconds(0.6))
                save(w, "setup-guide-small")
                w.close()
            }
            WindowManager.shared.showShareFerry()
            try? await Task.sleep(for: .seconds(1))
            if let w = NSApp.windows.first(where: { $0.title == "Share Ferry with a Friend" }) {
                save(w, "share")
                w.setContentSize(NSSize(width: 540, height: 1080))
                try? await Task.sleep(for: .seconds(0.6))
                save(w, "share-tall")
                w.close()
            }
            WindowManager.shared.showSettings()
            try? await Task.sleep(for: .seconds(1))
            for w in NSApp.windows where w.title == "Ferry Settings" {
                log("window '\(w.title)' \(type(of: w)) visible=\(w.isVisible) frame=\(w.frame) mine=\(w === WindowManager.shared.settings)")
            }
            if let w = WindowManager.shared.settings { save(w, "settings"); w.close() }
            log("static snapshots done; activation=\(NSApp.activationPolicy().rawValue) statusItem=\(StatusBarController.shared.isVisible)")
            // From now on, capture popups as they appear (and again when they change).
            var shots: [ObjectIdentifier: Int] = [:]
            while true {
                for w in NSApp.windows where w is PopupPanel && w.isVisible && w.alphaValue > 0.9 {
                    let k = ObjectIdentifier(w)
                    guard shots[k, default: 0] < 2 else { continue }
                    shots[k, default: 0] += 1
                    popupCount += 1
                    save(w, "popup-\(popupCount)")
                }
                // --snapshot-accept: answer offers like a user would (Accept + "Always accept").
                if LaunchOptions.args.contains("--snapshot-accept") {
                    for p in AppModel.shared.pendingOffers where Date().timeIntervalSince(p.incoming.receivedAt) > 2 {
                        p.alwaysAccept = true
                        AppModel.shared.respond(to: p, accept: true)
                        log("accepted offer from \(p.offer.senderName)")
                    }
                }
                try? await Task.sleep(for: .seconds(0.3))
            }
        }
    }

    private static var mainWindow: NSWindow? {
        if WindowManager.shared.main == nil { WindowManager.shared.showMain() }
        return WindowManager.shared.main
    }

    private static var popoverWindow: NSWindow? {
        NSApp.windows.first { String(describing: type(of: $0)).contains("Popover") && $0.isVisible }
    }

    private static func resizeMain(_ w: CGFloat, _ h: CGFloat) {
        guard let win = mainWindow else { return }
        win.setContentSize(NSSize(width: w, height: h))
        log("main requested \(Int(w))x\(Int(h)) → content \(Int(win.contentLayoutRect.width))x\(Int(win.frame.height)) frame")
    }

    static func save(_ w: NSWindow, _ name: String) {
        guard let dir, let view = w.contentView?.superview ?? w.contentView else { return }
        let rect = view.bounds
        guard let rep = view.bitmapImageRepForCachingDisplay(in: rect) else { return }
        view.cacheDisplay(in: rect, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        let url = dir.appendingPathComponent(name + ".png")
        try? png.write(to: url)
        log("saved \(name) \(Int(rect.width))x\(Int(rect.height))")
    }

    static func log(_ s: String) {
        FileHandle.standardError.write("[snapshot] \(s)\n".data(using: .utf8)!)
    }
}
