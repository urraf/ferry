import AppKit
import FerryCore
import SwiftUI
import UserNotifications

/// Owns the AppKit windows so they can be (re)opened from anywhere — Dock, menu bar, Services.
@MainActor
final class WindowManager {
    static let shared = WindowManager()
    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var setupWindow: NSWindow?
    private var shareWindow: NSWindow?

    var main: NSWindow? { mainWindow }
    var settings: NSWindow? { settingsWindow }

    func showMain() {
        if mainWindow == nil {
            let host = NSHostingController(rootView: MainView().environmentObject(AppModel.shared))
            // Window min size follows the SwiftUI minimum, so content can never be squeezed out.
            host.sizingOptions = [.minSize]
            let w = NSWindow(contentViewController: host)
            w.title = LaunchOptions.isTestInstance ? "Ferry (TEST)" : "Ferry"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.contentMinSize = NSSize(width: 420, height: 360)
            w.setContentSize(LaunchOptions.windowSize ?? NSSize(width: 760, height: 600))
            w.center()
            if LaunchOptions.windowSize == nil && !LaunchOptions.isTestInstance {
                w.setFrameAutosaveName("FerryMainWindow")
            }
            w.collectionBehavior.insert(.fullScreenPrimary)
            mainWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    func showSettings() {
        settingsWindow = present(settingsWindow, title: "Ferry Settings", size: NSSize(width: 520, height: 640)) {
            SettingsView().environmentObject(AppModel.shared)
        }
    }

    func showSetupGuide() {
        setupWindow = present(setupWindow, title: "Ferry Setup Guide", size: NSSize(width: 520, height: 640)) {
            SetupGuideView(close: { WindowManager.shared.setupWindow?.close() }).environmentObject(AppModel.shared)
        }
    }

    func showShareFerry() {
        shareWindow = present(shareWindow, title: "Share Ferry with a Friend", size: NSSize(width: 540, height: 620)) {
            ShareFerryView().environmentObject(AppModel.shared)
        }
    }

    /// Resizable utility window; the content scrolls, the window can't shrink below the view's minimum.
    private func present<V: View>(_ existing: NSWindow?, title: String, size: NSSize,
                                  @ViewBuilder content: () -> V) -> NSWindow {
        let w: NSWindow
        if let existing {
            w = existing
        } else {
            let host = NSHostingController(rootView: content())
            host.sizingOptions = [.minSize]
            w = NSWindow(contentViewController: host)
            w.title = title
            w.styleMask = [.titled, .closable, .resizable]
            w.isReleasedWhenClosed = false
            w.setContentSize(size)
            w.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        return w
    }
}

/// User notifications (offer, finished, failed).
final class Notifier: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = Notifier()
    private var center: UNUserNotificationCenter { UNUserNotificationCenter.current() }

    func setup() {
        center.delegate = self
        let accept = UNNotificationAction(identifier: "accept", title: "Accept", options: [])
        let decline = UNNotificationAction(identifier: "decline", title: "Decline", options: [.destructive])
        let reveal = UNNotificationAction(identifier: "reveal", title: "Show in Finder", options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "offer", actions: [accept, decline], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "received", actions: [reveal], intentIdentifiers: [], options: []),
        ])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func post(title: String, body: String, id: String, category: String? = nil, userInfo: [String: String] = [:]) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        c.userInfo = userInfo
        if let category { c.categoryIdentifier = category }
        center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
    }

    @MainActor
    func postOffer(_ p: PendingOffer) {
        let o = p.offer
        let body = o.isText
            ? String((o.text ?? "").prefix(160))
            : "\(o.files.count == 1 ? Sanitizer.components(o.files[0].name).last ?? "1 file" : "\(o.files.count) files") · \(Fmt.bytes(o.totalSize))"
        post(title: "\(o.senderName) wants to send you \(o.isText ? "text" : "files")", body: body,
             id: p.id.uuidString, category: "offer", userInfo: ["offer": p.id.uuidString])
    }

    func postReceived(title: String, body: String, id: String) {
        post(title: title, body: body, id: id, category: "received", userInfo: ["transfer": id])
    }

    func remove(id: String) {
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let model = AppModel.shared
                if let s = info["offer"] as? String, let id = UUID(uuidString: s) {
                    switch action {
                    case "accept": model.respond(toOfferId: id, accept: true)
                    case "decline": model.respond(toOfferId: id, accept: false)
                    default: PopupCenter.shared.relayout()
                    }
                } else if let s = info["transfer"] as? String, let id = UUID(uuidString: s),
                          let item = model.transfers.first(where: { $0.id == id }) {
                    model.reveal(item.savedItems)
                } else {
                    WindowManager.shared.showMain()
                }
            }
        }
        completionHandler()
    }
}
