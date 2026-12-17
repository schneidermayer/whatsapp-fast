// Run from the repository root with make ui-test or make e2e-test CASE=chat.
// All Accessibility operations target a newly launched offline demo by PID.
import AppKit
import ApplicationServices

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(element, key as CFString, &value)
    return value
}

func find(_ node: AXUIElement, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
    if match(node) { return node }
    for child in read(node, "AXChildren") as? [AXUIElement] ?? [] {
        if let result = find(child, match) { return result }
    }
    return nil
}

func wait(_ description: String, _ condition: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(8)
    while !condition() {
        if Date() > deadline { throw Failure("Timed out waiting for \(description)") }
        Thread.sleep(forTimeInterval: 0.1)
    }
}

final class Fixture {
    let process = Process()
    let bundle = URL(fileURLWithPath: ".build/whatsapp-fast.app")
    lazy var app = AXUIElementCreateApplication(process.processIdentifier)
    var window: AXUIElement? { (read(app, "AXWindows") as? [AXUIElement])?.first }
    func start() throws {
        process.executableURL = bundle.appendingPathComponent("Contents/MacOS/whatsapp-fast")
        process.arguments = ["--demo"]
        try process.run()
        try wait("demo window") {
            guard let window else { return false }
            return (read(window, "AXTitle") as? String)?.contains("Demo") == true
        }
        _ = try element("composer")
    }
    func element(_ identifier: String) throws -> AXUIElement {
        var result: AXUIElement?
        try wait(identifier) {
            guard let window else { return false }
            result = find(window) { read($0, "AXIdentifier") as? String == identifier }
            return result != nil
        }
        return result!
    }
    func text(_ expected: String) throws {
        try wait(expected) {
            guard let window else { return false }
            return find(window) { read($0, "AXValue") as? String == expected } != nil
        }
    }
    func press(_ node: AXUIElement) throws {
        guard AXUIElementPerformAction(node, "AXPress" as CFString) == .success else { throw Failure("AXPress failed") }
    }
    func enter(_ value: String, in identifier: String = "composer") throws {
        let field = try element(identifier)
        AXUIElementSetAttributeValue(field, "AXFocused" as CFString, kCFBooleanTrue)
        try wait("composer focus") { read(field, "AXFocused") as? Bool == true }
        guard AXUIElementSetAttributeValue(field, "AXValue" as CFString, value as CFString) == .success else {
            throw Failure("Cannot set composer value")
        }
    }
    func returnKey(shift: Bool) throws {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: down) else {
                throw Failure("Could not create Return event")
            }
            event.flags = shift ? .maskShift : []
            event.postToPid(process.processIdentifier)
        }
    }
    func insertBreak(in identifier: String) throws {
        let field = try element(identifier)
        try enter("firstsecond", in: identifier)
        var caret = CFRange(location: 5, length: 0)
        let selection = AXValueCreate(.cfRange, &caret)!
        guard AXUIElementSetAttributeValue(field, "AXSelectedTextRange" as CFString, selection) == .success else {
            throw Failure("Could not place the caret")
        }
        try returnKey(shift: true)
        try wait("Shift+Return to insert a line break at the caret") {
            read(field, "AXValue") as? String == "first\nsecond"
        }
    }
    func menuItem(_ title: String) throws {
        var item: AXUIElement?
        try wait(title) {
            item = find(app) {
                read($0, "AXRole") as? String == "AXMenuItem" && read($0, "AXTitle") as? String == title
            }
            return item != nil
        }
        try press(item!)
    }
    func archive() throws {
        try menuItem("Archive or Unarchive")
        try wait("archive to clear the conversation") {
            guard let window else { return false }
            return find(window) { read($0, "AXIdentifier") as? String == "composer" } == nil
        }
        try press(element("tab.Archived"))
        try press(element("row.12000@g.us"))
        _ = try element("composer")
        try menuItem("Archive or Unarchive")
        try text("No archived chats")
        try press(element("tab.Chats"))
        _ = try element("row.12000@g.us")
    }
    func media() throws {
        try press(element("tab.Communities"))
        try press(element("community.12001@g.us"))
        try text("Meet at the trailhead at 9?")
        try press(element("tab.Chats"))
        try press(element("row.41790000002@s.whatsapp.net"))
        try text("Voice message")
        try press(element("chatInfo"))
        _ = try element("disappearingMessages")
        try press(element("chat.media"))
        _ = try element("media.filter")
        try press(element("row.41790000002@s.whatsapp.net"))
        try text("Voice message")
    }
    func messageMenu(_ title: String) throws {
        var node = try element("message.keys")
        for _ in 0..<4 {
            if AXUIElementPerformAction(node, "AXShowMenu" as CFString) == .success {
                try menuItem(title)
                return
            }
            guard let parent = read(node, "AXParent") else { break }
            node = parent as! AXUIElement
        }
        throw Failure("No message menu")
    }
    func sharing() throws {
        try messageMenu("Reply")
        try enter("Quoted reply")
        try press(element("send"))
        try text("Quoted reply")
        try press(element("quote.keys"))
        try messageMenu("Select messages…")
        try press(element("select.studio"))
        try press(element("selection.forward"))
        try text("2 messages")
        try press(element("recipient.41790000001@s.whatsapp.net"))
        try press(element("forward.confirm"))
        try text("Forwarded")
        try text("Studio’s booked for Thursday 🎛️")
        try text("Can you bring the little synth too?")
    }
    func poll() throws {
        try press(element("chat.menu"))
        try menuItem("New poll…")
        try enter("When should we meet?", in: "poll.question")
        try enter("Friday", in: "poll.option.0")
        try enter("Saturday", in: "poll.option.1")
        try press(element("poll.send"))
        try text("When should we meet?")
        var vote: AXUIElement?
        try wait("first poll option") {
            guard let window else { return false }
            vote = find(window) { (read($0, "AXIdentifier") as? String)?.hasPrefix("poll.vote.") == true }
            return vote != nil
        }
        try press(vote!)
    }
    func statusLines() throws {
        try press(element("tab.Updates"))
        try press(element("status.author.41790000002@s.whatsapp.net"))
        try insertBreak(in: "status.reply")
        try press(element("status.new"))
        try insertBreak(in: "status.text")
    }
    func multiline() throws {
        try insertBreak(in: "composer")
        let field = try element("composer")
        try returnKey(shift: false)
        try wait("Return to clear the draft") { read(field, "AXValue") as? String == "" }
        try text("first\nsecond")
    }
    func lifecycle() throws {
        try enter("Keep this draft")
        guard let window, let close = read(window, "AXCloseButton") else { throw Failure("Missing close button") }
        try press(close as! AXUIElement)
        try wait("window close") { self.window == nil }
        guard process.isRunning else { throw Failure("App quit on close") }
        let reopen = Process()
        reopen.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        reopen.arguments = [bundle.path]
        try reopen.run()
        reopen.waitUntilExit()
        try wait("same process to reopen") { self.window != nil }
        guard try read(element("composer"), "AXValue") as? String == "Keep this draft" else {
            throw Failure("Draft lost on reopen")
        }
    }
    func navigation() throws {
        try press(element("tab.Calls"))
        try text("Calls")
        try press(element("tab.Updates"))
        try text("Updates")
        try press(element("tab.Chats"))
        _ = try element("composer")
        try press(element("settings"))
        try text("Settings")
    }
    func group() throws {
        try press(element("chatInfo"))
        try text("3 members")
        try text("Admin")
    }
    func chat() throws {
        func expectDraft(_ expected: String) throws {
            try wait("composer value '\(expected)'") {
                guard let window, let field = find(window, { read($0, "AXIdentifier") as? String == "composer" })
                else { return false }
                return read(field, "AXValue") as? String == expected
            }
        }
        let message = "hello from the offline test"
        try enter(message)
        try expectDraft(message)
        try press(element("row.41790000001@s.whatsapp.net"))
        try expectDraft("")
        try enter("private draft")
        try expectDraft("private draft")
        try press(element("row.12000@g.us"))
        try expectDraft(message)
        try press(element("send"))
        try expectDraft("")
        try text(message)
        try press(element("row.41790000001@s.whatsapp.net"))
        try expectDraft("private draft")
        try press(element("row.12000@g.us"))
        try expectDraft("")
        try text(message)
    }
    func stop() {
        if process.isRunning {
            NSRunningApplication(processIdentifier: process.processIdentifier)?.terminate()
            for _ in 0..<20 where process.isRunning { Thread.sleep(forTimeInterval: 0.1) }
            if process.isRunning { process.terminate() }
        }
    }
}

do {
    guard AXIsProcessTrusted() else { throw Failure("The test runner needs Accessibility access.") }
    guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.schneidermayer.whatsapp-fast").isEmpty
    else {
        throw Failure("Quit whatsapp-fast before UI testing to isolate the demo.")
    }
    guard CommandLine.arguments.count > 1 else { throw Failure("Choose ui or e2e.") }
    let cases =
        CommandLine.arguments[1] == "ui"
        ? ["navigation", "lifecycle", "group", "multiline", "statusLines", "archive", "media", "sharing", "poll"]
        : ["chat"]
    let tests = CommandLine.arguments.count > 2 ? Array(CommandLine.arguments.dropFirst(2)) : cases
    for name in tests {
        guard cases.contains(name) else { throw Failure("Unknown case: \(name)") }
        let fixture = Fixture()
        defer { fixture.stop() }
        try fixture.start()
        switch name {
        case "archive": try fixture.archive()
        case "media": try fixture.media()
        case "sharing": try fixture.sharing()
        case "poll": try fixture.poll()
        case "statusLines": try fixture.statusLines()
        case "multiline": try fixture.multiline()
        case "group": try fixture.group()
        case "navigation": try fixture.navigation()
        case "lifecycle": try fixture.lifecycle()
        default: try fixture.chat()
        }
        print("PASS \(name)")
    }
} catch {
    fputs("\(error)\n", stderr)
    exit(1)
}
