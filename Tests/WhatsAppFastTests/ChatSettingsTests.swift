import SQLite3
import XCTest

@testable import WhatsAppFast

final class ChatSettingsTests: XCTestCase {
    @MainActor func testChatActionsAndRemoteChanges() async throws {
        let store = Store(demo: true)
        try store.start()
        defer { store.stop() }
        for _ in 0..<120 where !store.online { try await Task.sleep(for: .milliseconds(20)) }
        let chat = try XCTUnwrap(store.chats.first { $0.unread > 0 }?.id)
        let unread = store.unread
        store.pin(chat, true)
        XCTAssertEqual(store.chats.first?.id, chat)
        store.open(chat)
        store.setDraft("later", for: chat)
        store.archive(chat, true)
        XCTAssertNil(store.selected)
        XCTAssertTrue(store.prefs.archived.contains(chat))
        XCTAssertFalse(store.prefs.pinned.contains(chat))
        XCTAssertLessThan(store.unread, unread)
        store.open(chat)
        XCTAssertEqual(store.section, .archived)
        XCTAssertEqual(store.drafts[chat], "later")
        store.archive(chat, false)
        XCTAssertEqual(store.unread, unread)
        let until = now + 28800
        store.mute(chat, until: until)
        XCTAssertEqual(store.prefs.mutedUntil?[chat], until)
        XCTAssertLessThan(store.unread, unread)
        store.mute(chat, until: -1)
        XCTAssertTrue(store.prefs.muted.contains(chat))
        XCTAssertNil(store.prefs.mutedUntil?[chat])
        let event = #"{"type":"settings","settings":[{"chat":"\#(chat)","mutedUntil":0,"pinned":true}]}"#
        store.receive(try JSONDecoder().decode(Event.self, from: Data(event.utf8)))
        XCTAssertEqual(store.unread, unread)
        XCTAssertTrue(store.prefs.pinned.contains(chat))
        store.markRead(chat, true)
        for _ in 0..<120 where store.hasUnread(chat) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(store.hasUnread(chat))
        store.markRead(chat, false)
        XCTAssertTrue(store.hasUnread(chat))
        store.receive(Event(type: "markRead", chat: chat, time: now, active: true))
        XCTAssertFalse(store.hasUnread(chat))
        store.archive(chat, true)
        store.receive(Event(type: "autoUnarchive", active: true))
        store.receive(Event(type: "messages", messages: [Message(chat: chat, sender: chat, text: "hello")]))
        for _ in 0..<120 where store.prefs.archived.contains(chat) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(store.prefs.archived.contains(chat))
    }

    func testStarBeforeOriginal() throws {
        let db = try Database()
        let original = Message(chat: "2@lid", sender: "2@lid", text: "note")
        var star = Message(
            chat: original.chat, sender: "me", mine: true, kind: "star", target: original.id, starred: true)
        try db.ingest([star], unread: false)
        XCTAssertTrue(try db.list().isEmpty)
        try db.ingest([original], unread: false)
        XCTAssertEqual(try db.list(starred: true).first?.id, original.id)
        star.starred = false
        try db.ingest([star], unread: false)
        XCTAssertTrue(try db.list(starred: true).isEmpty)
    }

    func testReadThroughTimestamp() throws {
        let db = try Database()
        let early = Message(chat: "1@g.us", sender: "2@lid", time: 100)
        let late = Message(chat: early.chat, sender: "3@lid", time: 120)
        try db.ingest([early, late], unread: true)
        XCTAssertFalse(try db.clearUnread(early.chat, through: 99))
        XCTAssertTrue(try db.clearUnread(early.chat, through: 100))
        XCTAssertEqual(try db.summaries().first?.unread, 1)
        XCTAssertEqual(try db.markRead(early.chat, through: 119), [:])
        XCTAssertEqual(try db.markRead(early.chat, through: 120), [late.sender: [late.id]])
    }

    func testArchiveImportRequiresSameAccountAndNeverChangesSource() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Chat Storage #1?.sqlite")
        let cache = try Database(root: root)
        XCTAssertThrowsError(try cache.archivedChats(from: file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        let setup = """
            CREATE TABLE ZWACHATSESSION(Z_PK INTEGER PRIMARY KEY, ZARCHIVED INTEGER);
            CREATE TABLE ZWAMESSAGE(ZCHATSESSION INTEGER, ZISFROMME INTEGER, ZSTANZAID TEXT);
            CREATE INDEX msgid ON ZWAMESSAGE(ZSTANZAID);
            INSERT INTO ZWACHATSESSION VALUES (1,1),(2,0),(3,1),(4,1);
            INSERT INTO ZWAMESSAGE VALUES (1,1,'AAAAAAAAAAAAAAAA'),(2,1,'BBBBBBBBBBBBBBBB'),
                (3,0,'CCCCCCCCCCCCCCCC'),(4,1,'DDDDDDDDDDDDDDDD');
            """
        XCTAssertEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let snapshot = try Data(contentsOf: file)
        try cache.ingest(
            [
                Message(id: "AAAAAAAAAAAAAAAA", chat: "1@lid", sender: "me", mine: true),
                Message(id: "CCCCCCCCCCCCCCCC", chat: "3@lid", sender: "3@lid"),
                Message(id: "DDDDDDDDDDDDDDDD", chat: "4@lid", sender: "4@lid"),
            ], unread: false)
        XCTAssertThrowsError(try cache.archivedChats(from: file))
        try cache.ingest([Message(id: "BBBBBBBBBBBBBBBB", chat: "2@lid", sender: "me", mine: true)], unread: false)
        XCTAssertEqual(try cache.archivedChats(from: file), ["1@lid", "3@lid"])
        XCTAssertEqual(try Data(contentsOf: file), snapshot)
    }

    func testLegacyPreferences() throws {
        let old =
            #"{"muted":["m"],"pinned":["p"],"archived":["a"],"presence":true,"receipts":true,"notifications":false}"#
        let prefs = try JSONDecoder().decode(Preferences.self, from: Data(old.utf8))
        XCTAssertEqual(prefs.archived, ["a"])
        XCTAssertNil(prefs.downloadPreviews)
        XCTAssertNil(prefs.mutedUntil)
    }
}
