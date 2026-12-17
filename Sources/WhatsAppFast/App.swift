import SwiftUI
import UserNotifications

extension Notification.Name {
    static let searchChats = Notification.Name("searchChats")
}

@main
struct Launcher {
    @MainActor static func main() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private let store = Store(demo: CommandLine.arguments.contains("--demo"))
    private var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeMenu()
        if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1160, height: 760),
            styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window = w
        w.isReleasedWhenClosed = false
        w.title = store.demo ? "whatsapp-fast — Demo" : "whatsapp-fast"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.delegate = self
        w.contentView = NSHostingView(rootView: RootView(store: store).ignoresSafeArea())
        w.minSize = NSSize(width: 840, height: 550)
        w.setContentSize(NSSize(width: 1210, height: 760))
        w.center()
        if !store.demo { w.setFrameAutosaveName("Main") }
        do { try store.start() } catch { store.error = error.localizedDescription }
        showWindow()
    }

    @objc func showWindow() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }
    func windowDidBecomeKey(_ notification: Notification) { store.active(true) }
    func windowDidResignKey(_ notification: Notification) { store.active(false) }
    func applicationWillTerminate(_ notification: Notification) { store.stop() }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completion: @escaping () -> Void
    ) {
        let chat = response.notification.request.content.userInfo["chat"] as? String
        Task { @MainActor in
            self.showWindow()
            if let chat { self.store.open(chat) }
            completion()
        }
    }

    @objc func settings() {
        showWindow()
        store.panel = .settings
    }
    @objc func newChat() {
        showWindow()
        store.panel = .newChat
    }
    @objc func newGroup() {
        showWindow()
        store.panel = .group
    }
    @objc func searchChats() {
        showWindow()
        store.section = .chats
        store.search()
        DispatchQueue.main.async { NotificationCenter.default.post(name: .searchChats, object: nil) }
    }
    @objc func chatInfo() {
        if let id = store.selected { store.panel = .info(id) }
    }
    @objc func toggleArchive() {
        guard let id = store.selected, store.panel == nil, store.online,
            store.section != .calls, store.section != .updates
        else { return }
        store.archive(id, !store.prefs.archived.contains(id))
    }
    @objc func findChat() {
        showWindow()
        store.find.toggle()
    }

    private func makeMenu() {
        let main = NSMenu()
        func menu(_ name: String) -> NSMenu {
            let bar = main.addItem(withTitle: name, action: nil, keyEquivalent: "")
            let m = NSMenu(title: name)
            bar.submenu = m
            return m
        }
        let app = menu("whatsapp-fast")
        app.addItem(withTitle: "Settings…", action: #selector(settings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide whatsapp-fast", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        app.addItem(
            withTitle: "Quit whatsapp-fast \(version)", action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q")
        let file = menu("File")
        file.addItem(withTitle: "New Chat…", action: #selector(newChat), keyEquivalent: "n").target = self
        file.addItem(withTitle: "New Group…", action: #selector(newGroup), keyEquivalent: "N").target = self
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = menu("Edit")
        for (title, key, action) in [
            ("Undo", "z", "undo:"), ("Redo", "Z", "redo:"), ("Cut", "x", "cut:"), ("Copy", "c", "copy:"),
            ("Paste", "v", "paste:"), ("Select All", "a", "selectAll:"),
        ] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        edit.addItem(withTitle: "Search Chats", action: #selector(searchChats), keyEquivalent: "f").target = self
        let find = edit.addItem(withTitle: "Find in Chat", action: #selector(findChat), keyEquivalent: "f")
        find.keyEquivalentModifierMask = [.option, .command]
        find.target = self
        let chat = menu("Chat")
        chat.addItem(withTitle: "Chat Info", action: #selector(chatInfo), keyEquivalent: "I").target = self
        chat.addItem(withTitle: "Archive or Unarchive", action: #selector(toggleArchive), keyEquivalent: "E").target =
            self
        let windows = menu("Window")
        windows.addItem(withTitle: "Show Chats", action: #selector(showWindow), keyEquivalent: "0").target = self
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.windowsMenu = windows
        NSApp.mainMenu = main
    }
}
