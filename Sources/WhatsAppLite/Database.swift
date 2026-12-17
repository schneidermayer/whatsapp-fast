import Foundation
import SQLite3

struct Summary: Identifiable {
    var id: String { message.chat }
    let message: Message
    let unread: Int
}

struct CacheFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

// The store owns a serial queue for this connection. The UI only receives value snapshots.
final class Database: @unchecked Sendable {
    private var db: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let root: URL?

    init(root: URL? = nil) throws {
        self.root = root
        let path = root?.appendingPathComponent("chats.sqlite").path ?? ":memory:"
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw CacheFailure("Cannot open chat cache.") }
        guard
            sqlite3_exec(
                db,
                """
                PRAGMA journal_mode=WAL;
                PRAGMA synchronous=NORMAL;
                PRAGMA secure_delete=ON;
                CREATE TABLE IF NOT EXISTS message(chat TEXT,id TEXT,time INTEGER,expires INTEGER,body TEXT,
                    unread INTEGER,star INTEGER,media INTEGER,data TEXT,PRIMARY KEY(chat,id));
                CREATE INDEX IF NOT EXISTS timeline ON message(chat,time DESC);
                CREATE INDEX IF NOT EXISTS recent ON message(time DESC);
                CREATE INDEX IF NOT EXISTS expiry ON message(expires) WHERE expires>0;
                CREATE INDEX IF NOT EXISTS unreadCount ON message(chat) WHERE unread=1;
                CREATE TABLE IF NOT EXISTS metadata(key TEXT PRIMARY KEY,data TEXT);
                CREATE TABLE IF NOT EXISTS deferred(chat TEXT,target TEXT,id TEXT,time INTEGER,data TEXT,PRIMARY KEY(chat,id));
                CREATE INDEX IF NOT EXISTS targets ON deferred(chat,target);
                """, nil, nil, nil) == SQLITE_OK
        else { throw failure }
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close(db)
    }

    private var failure: CacheFailure { CacheFailure(String(cString: sqlite3_errmsg(db))) }

    @discardableResult
    private func run(_ sql: String, _ args: [String] = []) throws -> [[String]] {
        var pointer = statements[sql]
        if pointer == nil {
            guard sqlite3_prepare_v2(db, sql, -1, &pointer, nil) == SQLITE_OK else { throw failure }
            statements[sql] = pointer
        }
        guard let statement = pointer else { throw failure }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (index, value) in args.enumerated() {
            guard
                sqlite3_bind_text(
                    statement, Int32(index + 1), value, -1,
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
            else { throw failure }
        }
        var result: [[String]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                result.append(
                    (0..<sqlite3_column_count(statement)).map {
                        sqlite3_column_text(statement, $0).map { String(cString: $0) } ?? ""
                    })
            default: throw failure
            }
        }
    }

    private func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private func decode<T: Decodable>(_ raw: String) throws -> T {
        try decoder.decode(T.self, from: Data(raw.utf8))
    }

    func save<T: Encodable>(_ key: String, _ value: T) throws {
        try run("INSERT OR REPLACE INTO metadata VALUES(?,?)", [key, json(value)])
    }

    func load<T: Decodable>(_ key: String) throws -> T? {
        try run("SELECT data FROM metadata WHERE key=?", [key]).first.map { try decode($0[0]) }
    }

    func reset() throws {
        for table in ["message", "metadata", "deferred"] { try run("DELETE FROM " + table) }
        try run("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    func message(_ chat: String, _ id: String) throws -> Message? {
        try run("SELECT data FROM message WHERE chat=? AND id=?", [chat, id]).first.map { try decode($0[0]) }
    }

    func update(_ m: Message) throws {
        try run(
            "UPDATE message SET data=?,body=?,star=?,media=? WHERE chat=? AND id=?",
            [json(m), m.preview.lowercased(), m.starred == true ? "1" : "0", m.media ? "1" : "0", m.chat, m.id])
    }

    private func apply(_ action: Message, to m: inout Message) {
        guard m.kind != "delete" else { return }
        switch action.kind {
        case "reaction":
            var reactions = m.reactions ?? [:]
            reactions[action.mine ? "me" : action.sender] = action.text.isEmpty ? nil : action.text
            m.reactions = reactions
        case "edit":
            guard m.mine == action.mine, m.mine || m.sender == action.sender else { return }
            m.text = action.text
            m.edited = true
        case "delete":
            guard m.mine == action.mine, m.mine || m.sender == action.sender else { return }
            discard(m)
            m = Message(
                id: m.id, chat: m.chat, sender: m.sender, mine: m.mine, time: m.time,
                kind: "delete", expires: m.expires)
        default: break
        }
    }

    @discardableResult
    func ingest(_ incoming: [Message], unread: Bool) throws -> [Message] {
        try run("BEGIN")
        var added = [Message]()
        do {
            for var m in incoming where (m.expires ?? .max) > now {
                if let target = m.target, ["reaction", "edit", "delete"].contains(m.kind) {
                    if var original = try message(m.chat, target) {
                        apply(m, to: &original)
                        try update(original)
                    } else {
                        try run(
                            "INSERT OR IGNORE INTO deferred VALUES(?,?,?,?,?)",
                            [m.chat, target, m.id, String(m.time), json(m)])
                    }
                    continue
                }
                let pending = try run(
                    "SELECT data FROM deferred WHERE chat=? AND target=? ORDER BY time", [m.chat, m.id])
                for row in pending { apply(try decode(row[0]), to: &m) }
                if !pending.isEmpty { try run("DELETE FROM deferred WHERE chat=? AND target=?", [m.chat, m.id]) }
                try run(
                    "INSERT OR IGNORE INTO message VALUES(?,?,?,?,?,?,?,?,?)",
                    [
                        m.chat, m.id, String(m.time), String(m.expires ?? 0), m.preview.lowercased(),
                        (unread || m.unread == true) && !m.mine && m.chat != statusID ? "1" : "0",
                        m.starred == true ? "1" : "0",
                        m.media ? "1" : "0", json(m),
                    ])
                if sqlite3_changes(db) == 1 { added.append(m) }
            }
            try run("COMMIT")
            return added
        } catch {
            _ = try? run("ROLLBACK")
            throw error
        }
    }

    func summaries(_ changed: Set<String>? = nil) throws -> [Summary] {
        let chats = try changed ?? Set(run("SELECT DISTINCT chat FROM message").map { $0[0] })
        return try chats.compactMap { chat in
            guard
                let row = try run(
                    """
                    SELECT data,(SELECT COUNT(*) FROM message WHERE chat=? AND unread=1)
                    FROM message WHERE chat=? ORDER BY time DESC,rowid DESC LIMIT 1
                    """, [chat, chat]
                ).first
            else { return nil }
            return Summary(message: try decode(row[0]), unread: Int(row[1]) ?? 0)
        }
    }

    func list(
        chat: String? = nil, search: String = "", starred: Bool = false,
        media: Bool = false, limit: Int = 80
    ) throws -> [Message] {
        var filters = [String]()
        var args = [String]()
        filters.append(chat == nil ? "chat<>?" : "chat=?")
        args.append(chat ?? statusID)
        if !search.isEmpty {
            filters.append("instr(body,?)>0")
            args.append(search.lowercased())
        }
        if starred { filters.append("star=1") }
        if media { filters.append("media=1") }
        args.append(String(limit))
        let sql =
            "SELECT data FROM message WHERE " + filters.joined(separator: " AND ")
            + " ORDER BY time DESC,rowid DESC LIMIT ?"
        return try run(sql, args).map { try decode($0[0]) }
    }

    func depth(_ m: Message) throws -> Int {
        let rows = try run("SELECT count(*) FROM message WHERE chat=? AND time>=?", [m.chat, String(m.time)])
        return Int(rows[0][0]) ?? 0
    }

    func markRead(_ chat: String) throws -> [String: [String]] {
        let items: [Message] = try run("SELECT data FROM message WHERE chat=? AND unread=1", [chat]).map {
            try decode($0[0])
        }
        if !items.isEmpty { try run("UPDATE message SET unread=0 WHERE chat=? AND unread=1", [chat]) }
        return Dictionary(grouping: items, by: \.sender).mapValues { $0.map(\.id) }
    }

    func expire(at timestamp: Int = now) throws -> Set<String> {
        let due: [Message] = try run("SELECT data FROM message WHERE expires>0 AND expires<=?", [String(timestamp)]).map
        { try decode($0[0]) }
        due.forEach(discard)
        if !due.isEmpty { try run("DELETE FROM message WHERE expires>0 AND expires<=?", [String(timestamp)]) }
        try run("DELETE FROM deferred WHERE time<?", [String(timestamp - 86400)])
        return Set(due.map(\.chat))
    }

    private func discard(_ m: Message) {
        guard let root, let path = m.path else { return }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        let media = root.appendingPathComponent("WhatsAppDevice/Media").resolvingSymlinksInPath().path
        if parent == media { try? FileManager.default.removeItem(at: url) }
    }
}
