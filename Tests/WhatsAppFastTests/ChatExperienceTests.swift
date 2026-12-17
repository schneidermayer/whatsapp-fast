import XCTest

@testable import WhatsAppFast

final class ChatExperienceTests: XCTestCase {
    func testMediaFiltersAreAppliedBeforeLimitAndRespectScope() throws {
        let db = try Database()
        var items = ["image", "video", "sticker", "audio", "voice", "document", "text"].enumerated().map {
            Message(chat: "group", sender: "alice", time: now - 20 + $0.offset, kind: $0.element)
        }
        items[6].text = "Go to https://example.org/studio"
        items.append(Message(chat: "other", sender: "bob", kind: "video"))
        items.append(Message(chat: statusID, sender: "bob", kind: "image"))
        try db.ingest(items, unread: false)
        XCTAssertEqual(try db.list(media: true).count, 7)
        XCTAssertEqual(try db.list(chat: "group", media: true).count, 6)
        for (filter, kinds) in [(MediaFilter.photos, ["sticker", "image"]), (.videos, ["video"]),
            (.audio, ["voice", "audio"]), (.documents, ["document"]), (.links, ["text"])] {
            let results = try db.list(chat: "group", media: true, filter: filter, limit: kinds.count)
            XCTAssertEqual(results.map(\.kind), kinds)
        }
        XCTAssertEqual(try db.list(search: "studio", media: true, filter: .links).first?.id, items[6].id)
    }

    func testForwardLimitsAndEligibility() {
        var item = Message(chat: "test", sender: "a", text: "hello", forwarded: true)
        XCTAssertFalse(Forwarding.canSelect(statusID, in: [], for: [item]))
        XCTAssertFalse(Forwarding.canSelect("2@g.us", in: ["1@g.us"], for: [item]))
        XCTAssertTrue(Forwarding.canSelect("1@g.us", in: ["1@g.us"], for: [item]))
        XCTAssertTrue(Forwarding.canSelect("2@lid", in: ["1@g.us"], for: [item]))
        XCTAssertFalse(Forwarding.canSelect("6@lid", in: ["1","2","3","4","5"], for: [item]))
        item.forwardingScore = 5
        XCTAssertFalse(Forwarding.canSelect("2@lid", in: ["1@lid"], for: [item]))
        item.kind = "unsupported"
        XCTAssertFalse(item.canShare)
        item.kind = "image"
        XCTAssertFalse(item.canShare)
        item.ref = "ref"
        XCTAssertTrue(item.canShare)
        item.expires = now
        XCTAssertFalse(item.canShare)
    }

    @MainActor func testForwardSelectionToTwoChatsInOrder() async throws {
        let store = Store(demo: true)
        try store.start()
        defer { store.stop() }
        for _ in 0..<120 where store.thread.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let first = try XCTUnwrap(store.thread.first)
        let last = try XCTUnwrap(store.thread.last)
        let peers: Set<String> = ["41790000001@s.whatsapp.net","41790000002@s.whatsapp.net"]
        store.forward([first, last], to: peers)
        XCTAssertEqual(store.selected, first.chat)
        for peer in peers {
            store.open(peer)
            for _ in 0..<120 where store.thread.last?.forwarded != true {
                try await Task.sleep(for: .milliseconds(20))
            }
            let forwarded = store.thread.filter { $0.forwarded == true }
            XCTAssertEqual(forwarded.map(\.text), [first.text, last.text])
            XCTAssertTrue(forwarded.allSatisfy { $0.quote == nil && $0.forwardingScore == 1 })
        }
        store.forward([first], to: peers)
        XCTAssertNotNil(store.error)
    }
}
