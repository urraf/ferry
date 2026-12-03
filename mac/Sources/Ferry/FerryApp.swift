import AppKit
import FerryCore
import SwiftUI

@main
enum Entry {
    static func main() {
        if let code = Headless.runIfRequested(CommandLine.arguments) { exit(code) }
        FerryApp.main()
    }
}

struct FerryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The menu bar item is an AppKit NSStatusItem (StatusBarController) so it can take drops;
        // windows are AppKit-managed (WindowManager). This never-inserted scene only carries the
        // menu commands (a `Settings {}` placeholder would open its own empty window).
        MenuBarExtra("Ferry", systemImage: "paperplane.fill", isInserted: .constant(false)) { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { WindowManager.shared.showSettings() }
                        .keyboardShortcut(",", modifiers: .command)
                }
                CommandGroup(replacing: .newItem) {
                    Button("Show Ferry Window") { WindowManager.shared.showMain() }
                        .keyboardShortcut("0", modifiers: .command)
                    Button("Send Files…") {
                        FilePicker.pickAny { AppModel.shared.presentShare(.files($0)) }
                    }
                    .keyboardShortcut("o", modifiers: .command)
                    Button("Refresh Devices") { AppModel.shared.refresh() }
                        .keyboardShortcut("r", modifiers: .command)
                    Divider()
                    Button("Open Downloads Folder") { AppModel.shared.openDownloads() }
                        .keyboardShortcut("d", modifiers: [.command, .shift])
                }
                CommandGroup(replacing: .help) {
                    Button("Setup Guide…") { WindowManager.shared.showSetupGuide() }
                    Button("Share Ferry with a Friend…") { WindowManager.shared.showShareFerry() }
                }
            }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let services = ServiceProvider()
    private var launched = false
    private var queuedURLs: [URL] = []
    private var launchedAsLoginItem = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        if let ev = NSAppleEventManager.shared().currentAppleEvent,
           ev.eventID == AEEventID(kAEOpenApplication),
           ev.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem {
            launchedAsLoginItem = true
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            Notifier.shared.setup()
            AppModel.shared.applyActivationPolicy()
            AppModel.shared.start()
            StatusBarController.shared.setup()
            NSApp.servicesProvider = services
            NSUpdateDynamicServices()
            // At login (or in menu-bar-only mode) stay quietly in the menu bar.
            if !launchedAsLoginItem && AppModel.shared.showDockIcon {
                WindowManager.shared.showMain()
            }
            launched = true
            DebugSnapshots.startIfRequested()
            if !queuedURLs.isEmpty {
                AppModel.shared.presentShare(.files(queuedURLs))
                queuedURLs = []
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quitting mid-transfer: confirm, then cancel every transfer and give the I/O threads a
    /// moment to delete their partial files before the process exits.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let running = AppModel.shared.runningSessions
            guard !running.isEmpty else { return .terminateNow }
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = running.count == 1 ? "A transfer is still in progress"
                                                   : "\(running.count) transfers are still in progress"
            alert.informativeText = "Quitting Ferry stops them. Sends you started can be resumed with Resume after you open Ferry again; partially received data is kept for 7 days."
            alert.addButton(withTitle: "Quit and Cancel Transfers")
            alert.addButton(withTitle: "Keep Running")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
            AppModel.shared.pauseRunningSendsForQuit()
            for s in running { s.cancel() }
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline, running.contains(where: { !$0.snapshot().state.isFinished }) {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            return .terminateNow
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { WindowManager.shared.showMain() }
        return false // handled; nothing for SwiftUI to open
    }

    /// Files dropped on the Dock icon / "Open With > Ferry".
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        MainActor.assumeIsolated {
            if launched { AppModel.shared.presentShare(.files(files)) } else { queuedURLs += files }
        }
    }
}

/// Finder Services: "Send with Ferry" (files, text, URLs).
final class ServiceProvider: NSObject {
    @objc func sendWithFerry(_ pboard: NSPasteboard, userData: String?,
                             error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let content: ShareContent?
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: opts) as? [URL], !urls.isEmpty {
            content = .files(urls)
        } else if let s = pboard.string(forType: .string) ?? pboard.string(forType: .URL), !s.isEmpty {
            content = .text(s)
        } else if let urls = pboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], let u = urls.first {
            content = .text(u.absoluteString)
        } else {
            content = nil
        }
        guard let content else {
            error.pointee = "Nothing to send." as NSString
            return
        }
        MainActor.assumeIsolated {
            NSApp.activate(ignoringOtherApps: true)
            AppModel.shared.presentShare(content)
        }
    }
}
