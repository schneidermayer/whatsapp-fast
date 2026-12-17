import XCTest

@testable import WhatsAppFast

final class UpdatesTests: XCTestCase {
    let person = "12025550100@s.whatsapp.net"
    let clock = 200_000

    func testStatusGroupingAndPlaybackOrder() {
        let own = Message(id: "mine", chat: statusID, sender: "myself", mine: true, time: clock - 10)
        let first = Message(id: "1", chat: statusID, sender: person, time: clock - 9)
        let second = Message(id: "2", chat: statusID, sender: person, time: clock - 9)
        let other = Message(id: "3", chat: statusID, sender: "2@lid", time: clock - 4)
        let feed = StatusFeed([other, second, first, own], at: clock)
        XCTAssertEqual(feed.authors.map(\.id), ["myself", "2@lid", person])
        XCTAssertEqual(feed.stories.map(\.id), ["mine", "3", "1", "2"])
    }

    func testStatusLifetimeAndRevocation() {
        var story = Message(chat: statusID, sender: person, time: clock)
        XCTAssertTrue(StatusFeed.isCurrent(story, at: clock + 86399))
        XCTAssertFalse(StatusFeed.isCurrent(story, at: clock + 86400))
        story.expires = clock + 30
        XCTAssertFalse(StatusFeed.isCurrent(story, at: clock + 30))
        story.kind = "delete"
        XCTAssertTrue(StatusFeed([story], at: clock).stories.isEmpty)
    }

    func testQuotedReplyNeverBroadcasts() throws {
        var story = Message(chat: statusID, sender: person, time: clock, text: "Hello")
        let reply = try XCTUnwrap(StatusFeed.reply(to: story, text: " ❤️ ", at: clock))
        XCTAssertEqual(reply.message, story)
        XCTAssertEqual(reply.text, "❤️")
        XCTAssertEqual(reply.chat, person)
        XCTAssertNil(StatusFeed.reply(to: story, text: "", at: clock))
        XCTAssertNil(StatusFeed.reply(to: story, text: "Hey", at: clock + 86400))
        story.mine = true
        XCTAssertNil(StatusFeed.reply(to: story, text: "Hey", at: clock))
        story.mine = false
        for invalid in [statusID, "1234@g.us", ""] {
            story.sender = invalid
            XCTAssertNil(StatusFeed.reply(to: story, text: "Hey", at: clock))
        }
    }

    func testPostsKeepMediaAndCaptions() throws {
        XCTAssertNil(StatusFeed.post(text: " \n ", file: nil))
        XCTAssertNil(StatusFeed.post(text: "", file: URL(fileURLWithPath: "/tmp/doc.pdf")))
        let plain = try XCTUnwrap(StatusFeed.post(text: " Hello ", file: nil))
        XCTAssertEqual(plain.kind, "text")
        XCTAssertEqual(plain.text, "Hello")
        for (name, kind) in [("Clip.mp4", "video"), ("Photo.JPG", "image")] {
            let file = URL(fileURLWithPath: "/tmp/" + name)
            let post = try XCTUnwrap(StatusFeed.post(text: "Caption", file: file))
            XCTAssertEqual(post.kind, kind)
            XCTAssertEqual(post.path, file.path)
            XCTAssertEqual(post.text, "Caption")
            XCTAssertEqual(post.chat, statusID)
            XCTAssertNil(post.message)
        }
    }

    @MainActor func testDemoPostRevokeAndPrivateReply() async throws {
        let store = Store(demo: true)
        try store.start()
        defer { store.stop() }
        func waitFor(_ condition: () -> Bool) async throws {
            for _ in 0..<150 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Timed out waiting for demo update")
        }

        try await waitFor { store.online && !store.statuses.isEmpty }
        let original = try XCTUnwrap(store.statuses.first { !$0.mine })
        store.send(try XCTUnwrap(StatusFeed.post(text: "New update", file: nil)))
        try await waitFor { store.statuses.contains { $0.mine && $0.text == "New update" } }
        let posted = try XCTUnwrap(store.statuses.first { $0.mine && $0.text == "New update" })
        XCTAssertEqual(try XCTUnwrap(posted.expires), posted.time + 86400, accuracy: 1)
        store.send(Request(type: "delete", chat: statusID, message: posted))
        try await waitFor { !StatusFeed(store.statuses, at: now).stories.contains { $0.id == posted.id } }

        store.send(try XCTUnwrap(StatusFeed.reply(to: original, text: "Sounds good", at: now)))
        store.open(original.sender)
        try await waitFor { store.thread.contains { $0.quote == original.id && $0.text == "Sounds good" } }
        XCTAssertFalse(store.statuses.contains { $0.text == "Sounds good" })
    }
}
