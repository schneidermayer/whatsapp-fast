import XCTest

@testable import WhatsAppFast

final class PollTests: XCTestCase {
    let chat = "123@g.us"
    let choices = ["Lunch", "Dinner"]

    func testOrderedVoteUpdatesAndRetraction() throws {
        let db = try Database()
        var poll = Message(
            id: "poll", chat: chat, sender: "alice", kind: "poll", text: "When?",
            poll: Poll(options: choices, limit: 1))
        let first = Ballot(choices: [Poll.hash("Lunch")], timestamp: 100)
        let second = Ballot(choices: [Poll.hash("Dinner")], timestamp: 101)
        let vote = Message(chat: chat, sender: "bob", kind: "vote", target: poll.id, vote: first)
        try db.ingest([vote, poll], unread: true)
        XCTAssertEqual(try db.message(chat, poll.id)?.poll?.votes?["bob"], first)
        poll.poll?.votes = ["bob": second]
        try db.ingest([poll, vote], unread: true)
        XCTAssertEqual(try db.message(chat, poll.id)?.poll?.votes?["bob"], second)
        let empty = Ballot(choices: [], timestamp: 102)
        let retract = Message(chat: chat, sender: "bob", kind: "vote", target: poll.id, vote: empty)
        try db.ingest([retract, vote], unread: true)
        XCTAssertEqual(try db.message(chat, poll.id)?.poll?.votes?["bob"], empty)
        XCTAssertEqual(try db.summaries().first?.unread, 1)
        XCTAssertEqual(try db.list().count, 1)
    }

    func testSelectionLimits() {
        let first = Ballot(choices: [Poll.hash("Lunch")], timestamp: 100)
        let single = Poll(options: choices, limit: 1, votes: ["me": first])
        XCTAssertEqual(single.selecting("Dinner"), ["Dinner"])
        XCTAssertTrue(single.selecting("Lunch").isEmpty)
        let multiple = Poll(options: choices, limit: 0, votes: ["me": first])
        XCTAssertEqual(multiple.selecting("Dinner"), choices)
        XCTAssertTrue(multiple.selecting("Lunch").isEmpty)
    }

    @MainActor func testCreateAndVoteInDemo() async throws {
        let store = Store(demo: true)
        try store.start()
        defer { store.stop() }
        for _ in 0..<120 where store.thread.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let chat = try XCTUnwrap(store.selected)
        store.send(Request(type: "poll", chat: chat, text: "When?", active: true, options: choices))
        for _ in 0..<120 where store.thread.last?.poll == nil { try await Task.sleep(for: .milliseconds(20)) }
        let question = try XCTUnwrap(store.thread.last)
        XCTAssertEqual(question.poll?.options, choices)
        XCTAssertEqual(question.preview, "Poll · When?")
        store.send(Request(type: "vote", chat: chat, message: question, options: choices))
        for _ in 0..<120 where store.thread.last?.poll?.votes == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.thread.last?.poll?.votes?["me"]?.choices, choices.map(Poll.hash))
        XCTAssertEqual(store.thread.last?.id, question.id)
    }
}
