import XCTest

@testable import WhatsAppFast

final class StoreTests: XCTestCase {
    func testClickableWebLinks() {
        let rich = MessageLinks.add(to: AttributedString("🎧 https://example.org/a and file:///tmp/a.txt"))
        XCTAssertEqual(rich.runs.compactMap { $0.link?.absoluteString }, ["https://example.org/a"])
    }

    func testDeviceProtocol() throws {
        let wire = #"{"type":"connection","state":"online","self":"123@s.whatsapp.net"}"#
        let online = try JSONDecoder().decode(Event.self, from: Data(wire.utf8))
        XCTAssertEqual(online.`self`, "123@s.whatsapp.net")
        let rows =
            #"{"type":"messages","history":true,"messages":[{"id":"123","chat":"456@g.us","sender":"555@lid","mine":false,"time":100,"name":"A","kind":"text","text":"😀","unread":true}]}"#
        let batch = try JSONDecoder().decode(Event.self, from: Data(rows.utf8))
        let db = try Database()
        try db.ingest(XCTUnwrap(batch.messages), unread: false)
        XCTAssertEqual(try db.summaries().first?.unread, 1)
        let request = Request(type: "react", chat: "456@g.us", text: "❤️", message: batch.messages?.first)
        let outbound = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertEqual(outbound["text"] as? String, "❤️")
        XCTAssertEqual((outbound["message"] as? [String: Any])?["id"] as? String, "123")
    }

    func testMentionMappingAndAttachmentTypes() {
        let (body, ids) = Composition.encode(
            "Hi @Mia Keller and @Jo", names: ["Jo": "2@lid", "Mia Keller": "1@s.whatsapp.net", "Noah": "3@lid"])
        XCTAssertEqual(body, "Hi @1 and @2")
        XCTAssertEqual(Set(ids), ["1@s.whatsapp.net", "2@lid"])
        XCTAssertEqual(Composition.kind(nil), "text")
        for (ext, kind) in ["JPEG": "image", "mp4": "video", "m4a": "audio", "pdf": "document"] {
            XCTAssertEqual(Composition.kind(URL(fileURLWithPath: "/example." + ext)), kind)
        }
    }

    @MainActor func testInternationalNumbers() async {
        XCTAssertEqual(RecipientView.phoneID("+41 (79) 000-00-01"), "41790000001@s.whatsapp.net")
        for bad in ["+", "", "+04", "tel:41790000001", "1111111111111111", "123@g.us"] {
            XCTAssertNil(RecipientView.phoneID(bad))
        }
    }

    @MainActor func testDraftsAcrossRestarts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func launch() async throws -> Store {
            let store = Store(demo: true)
            try store.start(demoRoot: root)
            for _ in 0..<120 where !store.online { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(store.online)
            return store
        }

        let first = try await launch()
        let group = try XCTUnwrap(first.selected)
        let peer = "41790000001@s.whatsapp.net"
        let text = "  Hello 🎧\nsecond line  "
        first.setDraft(text, for: group)
        first.open(peer)
        first.setDraft("private", for: peer)
        first.stop()

        let second = try await launch()
        XCTAssertEqual(second.drafts, [group: text, peer: "private"])
        second.open(group)
        second.setDraft("", for: group)
        second.stop()

        let third = try await launch()
        XCTAssertEqual(third.drafts, [peer: "private"])
        third.receive(Event(type: "connection", state: "loggedOut"))
        third.stop()
        XCTAssertTrue(third.drafts.isEmpty)
        let saved: [String: String]? = try Database(root: root).load("drafts")
        XCTAssertNil(saved)
    }

    @MainActor func testDisappearingMessages() async throws {
        let store = Store(demo: true)
        try store.start()
        defer { store.stop() }
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<150 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("No timer update")
        }
        try await wait { !store.thread.isEmpty }
        let chat = try XCTUnwrap(store.selected)
        let original = try XCTUnwrap(store.thread.first)
        let snapshot = #"{"type":"timers","history":true,"timers":{"123@lid":604800}}"#
        store.receive(try JSONDecoder().decode(Event.self, from: Data(snapshot.utf8)))
        store.send(Request(type: "timer", chat: chat, timer: 86400))
        XCTAssertEqual(store.timers, ["123@lid": 604800, chat: 86400])
        store.send(Request(type: "forward", chat: chat, message: original))
        store.send(Request(type: "timer", chat: chat, timer: 0))
        store.send(Request(type: "send", chat: chat, text: "Permanent"))
        try await wait { store.thread.last?.text == "Permanent" }
        let forwarded = try XCTUnwrap(store.thread.last { $0.forwarded == true })
        XCTAssertEqual(forwarded.expires, forwarded.time + 86400)
        XCTAssertNil(store.thread.last?.expires)
        XCTAssertNil(store.timers[chat])

        let short = Message(chat: chat, sender: original.sender, text: "Temporary", expires: now + 2)
        store.receive(Event(type: "messages", messages: [short]))
        try await wait { store.thread.contains(short) }
        store.quote = short
        store.panel = .forward([short])
        try await wait { !store.thread.contains(short) }
        XCTAssertNil(store.quote)
        XCTAssertNil(store.panel)
        XCTAssertTrue(store.thread.contains(forwarded))
        store.receive(Event(type: "connection", state: "loggedOut"))
        XCTAssertTrue(store.timers.isEmpty)
    }

    @MainActor func testGroupChatLifecycle() async throws {
        let store = Store(demo: true)
        try store.start()
        defer { store.stop() }
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<120 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("No store update")
        }
        try await wait { !store.thread.isEmpty }
        let m = try XCTUnwrap(store.thread.first)
        let peer = m.sender
        store.send(Request(type: "createGroup", text: "Test", members: [peer]))
        let group = try XCTUnwrap(store.selected)
        XCTAssertEqual(store.contacts[group]?.admins, [store.user])
        store.send(Request(type: "groupAction", chat: group, text: "New", kind: "rename"))
        XCTAssertEqual(store.name(group), "New")
        let member = "555@lid"
        for kind in ["add", "promote", "demote", "remove"] {
            store.send(Request(type: "groupAction", chat: group, kind: kind, members: [member]))
            XCTAssertEqual(store.contacts[group]?.admins?.contains(member), kind == "promote")
            XCTAssertEqual(store.contacts[group]?.members?.contains(member), kind != "remove")
        }
        store.send(Request(type: "forward", chat: group, message: m))
        try await wait { store.thread.first?.forwarded == true }
        let forwarded = try XCTUnwrap(store.thread.first)
        XCTAssertEqual(forwarded.text, m.text)
        store.send(Request(type: "send", chat: group, text: "reply", message: forwarded))
        try await wait { store.thread.last?.quote == forwarded.id }
        let reply = try XCTUnwrap(store.thread.last)
        store.send(Request(type: "edit", chat: group, text: "edited", message: reply))
        store.send(Request(type: "react", chat: group, text: "🔥", message: reply))
        store.star(reply)
        try await wait { store.thread.last?.starred == true && store.thread.last?.reactions?["me"] == "🔥" }
        XCTAssertEqual(store.thread.last?.text, "edited")
        store.receive(Event(type: "typing", chat: group, sender: peer, active: true))
        XCTAssertEqual(store.typing[group], peer)
        store.receive(Event(type: "typing", chat: group, sender: peer, active: false))
        XCTAssertNil(store.typing[group])
        store.send(Request(type: "delete", chat: group, message: reply))
        try await wait { store.thread.last?.kind == "delete" }
        store.send(Request(type: "groupAction", chat: group, kind: "leave"))
        XCTAssertNil(store.selected)
        store.receive(Event(type: "connection", state: "loggedOut"))
        XCTAssertTrue(store.contacts.isEmpty && store.thread.isEmpty && store.chats.isEmpty)
    }

    @MainActor func testMigratesLegacyDataDirectory() throws {
        for legacyName in ["wahtsapp-fast", "wahtsapp-lite"] {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }

            let legacy = tmp.appendingPathComponent(legacyName)
            try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
            try Data("ok".utf8).write(to: legacy.appendingPathComponent("chats.sqlite"))

            let resolved = try Store.resolveDataDirectory(in: tmp)
            XCTAssertEqual(resolved.lastPathComponent, "whatsapp-fast")
            XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: resolved.appendingPathComponent("chats.sqlite").path))
        }
    }
}
