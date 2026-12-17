import Foundation
import XCTest

@testable import WhatsAppFast

final class DatabaseTests: XCTestCase {
    private let group = "42@g.us"
    private let alice = "12025550101@s.whatsapp.net"
    private let bob = "12025550102@s.whatsapp.net"

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testHistoryAndLiveOverlapOnlyAddEachChatMessageOnce() throws {
        let db = try Database()
        let old = Message(id: "old", chat: group, sender: alice, time: 1, text: "Old")
        let live = Message(id: "same", chat: group, sender: bob, time: 2, text: "New")
        let direct = Message(id: live.id, chat: alice, sender: alice, time: 3, text: "Direct")
        XCTAssertEqual(try db.ingest([live, live, direct], unread: true), [live, direct])
        XCTAssertEqual(try db.ingest([old, live], unread: false), [old])
        XCTAssertTrue(try db.ingest([old, live], unread: true).isEmpty)
        XCTAssertEqual(try db.list(chat: group), [live, old])
        XCTAssertEqual(try db.message(alice, live.id), direct)
        let summaries = try db.summaries([group, "missing"])
        XCTAssertEqual(summaries.map(\.message), [live])
        XCTAssertEqual(summaries.first?.unread, 1)
    }

    func testReadReceiptsAreGroupedPerSenderAndScopedToChat() throws {
        let db = try Database()
        let rows = [
            Message(id: "a1", chat: group, sender: alice),
            Message(id: "b1", chat: group, sender: bob),
            Message(id: "a2", chat: group, sender: alice),
            Message(id: "mine", chat: group, sender: "self", mine: true),
            Message(id: "direct", chat: alice, sender: alice),
            Message(id: "story", chat: statusID, sender: alice),
        ]
        try db.ingest(rows, unread: true)
        XCTAssertEqual(try db.summaries([group]).first?.unread, 3)
        let read = try db.markRead(group)
        XCTAssertEqual(read.mapValues { $0.sorted() }, [alice: ["a1", "a2"], bob: ["b1"]])
        XCTAssertTrue(try db.markRead(group).isEmpty)
        XCTAssertTrue(try db.markRead(statusID).isEmpty)
        XCTAssertEqual(try db.summaries([group]).first?.unread, 0)
        XCTAssertEqual(try db.summaries([alice]).first?.unread, 1)
    }

    func testPaginationKeepsTiesStableAndCanReachAQuotedMessage() throws {
        let db = try Database()
        let history = (0..<210).map { i in
            Message(id: String(i), chat: group, sender: alice, time: 100 + i / 3)
        }
        try db.ingest(history, unread: false)
        try db.ingest([Message(chat: alice, sender: alice)], unread: true)
        let page = try db.list(chat: group, limit: 80)
        XCTAssertEqual(page, Array(history.suffix(80).reversed()))
        let target = history[16]
        let offset = try db.pageOffset(chat: group, around: target.id)
        XCTAssertEqual(offset, 154)
        let expanded = try db.list(chat: group, limit: 80, offset: offset)
        XCTAssertEqual(expanded[39], target)
        XCTAssertEqual(try db.pageOffset(chat: group, around: history[150].id), 0)
        XCTAssertEqual(try db.summaries([group]).first?.message, history.last)
    }

    func testSearchIsLiteralAndFiltersUseTheUpdatedMessage() throws {
        let db = try Database()
        var file = Message(
            id: "file", chat: group, sender: alice, kind: "document",
            filename: "Jade 50%_Bob's.pdf")
        let text = Message(chat: alice, sender: alice, text: "Jade 500 bobs", starred: true)
        let story = Message(chat: statusID, sender: bob, kind: "image", text: "Jade", starred: true)
        try db.ingest([text, file, story], unread: false)
        XCTAssertEqual(try db.list(search: "50%_BOB'S"), [file])
        XCTAssertEqual(try db.list(chat: alice, search: "jade"), [text])
        XCTAssertEqual(try db.list(starred: true), [text])
        XCTAssertEqual(try db.list(media: true), [file])
        XCTAssertEqual(try db.list(chat: statusID, media: true), [story])
        file.starred = true
        file.path = "/fictional/document"
        file.text = "Updated caption 🌿"
        try db.update(file)
        XCTAssertTrue(try db.list(search: "Bob's").isEmpty)
        XCTAssertEqual(try db.list(search: "🌿", starred: true, media: true), [file])
    }

    func testIndependentReactionsCanBeChangedOrRemoved() throws {
        let db = try Database()
        let original = Message(id: "m", chat: group, sender: alice)
        func reaction(_ sender: String, _ symbol: String) -> Message {
            Message(
                chat: group, sender: sender, mine: sender == "self", kind: "reaction",
                text: symbol, target: original.id)
        }
        try db.ingest([original], unread: false)
        let actions = [reaction(bob, "👍"), reaction("self", "🙂"), reaction(bob, "🎉")]
        XCTAssertTrue(try db.ingest(actions, unread: true).isEmpty)
        XCTAssertEqual(try db.message(group, "m")?.reactions, [bob: "🎉", "me": "🙂"])
        try db.ingest([reaction(bob, "")], unread: true)
        XCTAssertEqual(try db.message(group, "m")?.reactions, ["me": "🙂"])
        XCTAssertEqual(try db.list(chat: group).count, 1)
        XCTAssertEqual(try db.summaries([group]).first?.unread, 0)
    }

    func testDeferredEditsAndReactionsApplyInTimestampOrderOnlyOnce() throws {
        let db = try Database()
        let original = Message(id: "m", chat: group, sender: alice, time: 1, text: "Before")
        let edits = [
            Message(chat: group, sender: alice, time: 4, kind: "edit", text: "Final", target: "m"),
            Message(chat: group, sender: bob, time: 3, kind: "reaction", text: "✨", target: "m"),
            Message(chat: group, sender: alice, time: 2, kind: "edit", text: "Earlier", target: "m"),
        ]
        XCTAssertTrue(try db.ingest(edits + edits, unread: true).isEmpty)
        XCTAssertTrue(try db.list().isEmpty)
        let added = try db.ingest([original, original], unread: false)
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(added.first?.edited, true)
        XCTAssertEqual(added.first?.text, "Final")
        XCTAssertEqual(added.first?.reactions, [bob: "✨"])
        XCTAssertEqual(try db.list(search: "final"), added)
        XCTAssertTrue(try db.list(search: "before").isEmpty)
    }

    func testOtherGroupMembersCannotEditOrRevokeAnOriginal() throws {
        let db = try Database()
        let original = Message(id: "m", chat: group, sender: alice, text: "Original")
        let fakeEdit = Message(chat: group, sender: bob, kind: "edit", text: "Changed", target: "m")
        let fakeDelete = Message(chat: group, sender: bob, kind: "delete", target: "m")
        let myDelete = Message(chat: group, sender: "self", mine: true, kind: "delete", target: "m")
        try db.ingest([fakeEdit, original, fakeDelete, myDelete], unread: true)
        XCTAssertEqual(try db.list(chat: group), [original])
    }

    func testRevokeClearsContentAndSurvivesLateEditsReactionsAndHistory() throws {
        let db = try Database()
        let original = Message(
            id: "m", chat: group, sender: alice, kind: "image", text: "Picture",
            filename: "private.jpg", ref: "reference", expires: now + 3600, starred: true)
        let revoke = Message(chat: group, sender: alice, kind: "delete", target: "m")
        let edit = Message(chat: group, sender: alice, kind: "edit", text: "Changed", target: "m")
        let reaction = Message(chat: group, sender: bob, kind: "reaction", text: "✨", target: "m")
        try db.ingest([revoke, original, edit, reaction, original], unread: false)
        let removed = try XCTUnwrap(db.message(group, "m"))
        XCTAssertEqual(removed.kind, "delete")
        XCTAssertEqual(removed.expires, original.expires)
        XCTAssertEqual(removed.time, original.time)
        XCTAssertTrue(removed.text.isEmpty)
        XCTAssertNil(removed.filename)
        XCTAssertNil(removed.ref)
        XCTAssertNil(removed.reactions)
        XCTAssertTrue(try db.list(starred: true).isEmpty)
        XCTAssertTrue(try db.list(media: true).isEmpty)
        XCTAssertTrue(try db.list(search: "picture").isEmpty)
    }

    func testExpiryUsesTheDeadlineAndOnlyRemovesManagedFiles() throws {
        let root = try temporaryRoot()
        let db = try Database(root: root)
        let files = FileManager.default
        let media = root.appendingPathComponent("WhatsAppDevice/Media")
        try files.createDirectory(at: media, withIntermediateDirectories: true)
        let download = media.appendingPathComponent("download.jpg")
        let original = root.appendingPathComponent("original.jpg")
        try Data([1]).write(to: download)
        try Data([2]).write(to: original)

        let deadline = now + 3600
        let incoming = Message(chat: group, sender: alice, kind: "image", path: download.path, expires: deadline)
        let outgoing = Message(
            chat: group, sender: "self", mine: true, kind: "image",
            path: original.path, expires: deadline)
        let status = Message(chat: statusID, sender: alice, text: "Story", expires: deadline)
        let future = Message(chat: bob, sender: bob, expires: deadline + 60)
        let permanent = Message(chat: group, sender: alice, text: "Keep")
        let stale = Message(chat: alice, sender: alice, expires: now - 1)
        let added = try db.ingest([incoming, outgoing, status, future, permanent, stale], unread: true)
        XCTAssertFalse(added.contains(stale))
        XCTAssertEqual(try db.nextExpiry(), deadline)
        XCTAssertTrue(try db.expire(at: deadline - 1).isEmpty)
        XCTAssertTrue(files.fileExists(atPath: download.path))
        XCTAssertEqual(try db.expire(at: deadline), [group, statusID])
        XCTAssertEqual(try db.nextExpiry(), future.expires)
        XCTAssertFalse(files.fileExists(atPath: download.path))
        XCTAssertEqual(try Data(contentsOf: original), Data([2]))
        XCTAssertEqual(try db.list(chat: group), [permanent])
        XCTAssertEqual(try db.summaries([group]).first?.unread, 1)
        XCTAssertEqual(try db.list(chat: bob), [future])
        XCTAssertTrue(try db.list(chat: statusID).isEmpty)
        XCTAssertTrue(try db.expire(at: deadline).isEmpty)
    }

    func testOnlyAnAuthorizedRevokeRemovesCachedMedia() throws {
        let root = try temporaryRoot()
        let media = root.appendingPathComponent("WhatsAppDevice/Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let path = media.appendingPathComponent("attachment")
        try Data([1]).write(to: path)
        let db = try Database(root: root)
        let original = Message(id: "m", chat: group, sender: alice, kind: "document", path: path.path)
        let spoof = Message(chat: group, sender: bob, kind: "delete", target: "m")
        try db.ingest([original, spoof], unread: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        let revoke = Message(chat: group, sender: alice, kind: "delete", target: "m")
        try db.ingest([revoke], unread: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertNil(try db.message(group, "m")?.path)
    }

    func testPersistentCacheResetsMessagesMetadataAndPendingActions() throws {
        let root = try temporaryRoot()
        let original = Message(id: "first", chat: group, sender: alice, text: "Hello")
        let pending = Message(chat: group, sender: alice, kind: "edit", text: "Delayed", target: "future")
        do {
            let db = try Database(root: root)
            try db.ingest([original, pending], unread: true)
            try db.save("contacts", [Contact(id: alice, name: "Alice")])
        }
        do {
            let db = try Database(root: root)
            XCTAssertEqual(try db.message(group, "first"), original)
            XCTAssertEqual(try db.summaries().first?.unread, 1)
            let contacts: [Contact]? = try db.load("contacts")
            XCTAssertEqual(contacts?.first?.name, "Alice")
            try db.reset()
        }
        let fresh = try Database(root: root)
        XCTAssertTrue(try fresh.summaries().isEmpty)
        let contacts: [Contact]? = try fresh.load("contacts")
        XCTAssertNil(contacts)
        let next = Message(id: "future", chat: group, sender: alice, text: "Fresh")
        XCTAssertEqual(try fresh.ingest([next], unread: true), [next])
    }
}
