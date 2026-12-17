import Foundation
import ImageIO
import SQLite3
import UniformTypeIdentifiers

enum MediaFilter: String, CaseIterable {
    case all = "All"
    case photos = "Photos"
    case videos = "Videos"
    case audio = "Audio"
    case documents = "Files"
    case links = "Links"
}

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
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_URI
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else { throw CacheFailure("Cannot open chat cache.") }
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

    // Chat IDs can differ across devices. Match message IDs and direction, and
    // require outgoing matches in multiple chats before trusting this account.
    private func withOfficialChats<T>(from file: URL, _ read: ([[String]]) throws -> T) throws -> T {
        let unavailable = CacheFailure("Cannot read WhatsApp for Mac’s local data. Check access and try again.")
        guard file.isFileURL, (try? run("ATTACH DATABASE ? AS official", [file.absoluteString + "?mode=ro"])) != nil
        else { throw unavailable }
        defer { _ = try? run("DETACH DATABASE official") }
        try run("BEGIN")
        var committed = false
        defer { if !committed { _ = try? run("ROLLBACK") } }
        guard sqlite3_db_readonly(db, "official") == 1,
            let rows = try? run(
                """
                SELECT m.chat, MIN(c.ZARCHIVED), MAX(o.ZISFROMME), c.Z_PK
                FROM main.message m
                CROSS JOIN official.ZWAMESSAGE o ON o.ZSTANZAID=m.id
                JOIN official.ZWACHATSESSION c ON c.Z_PK=o.ZCHATSESSION
                WHERE m.chat<>? AND length(m.id)>=16 AND o.ZISFROMME=json_extract(m.data,'$.mine')
                GROUP BY m.chat HAVING count(DISTINCT c.Z_PK)=1
                """, [statusID])
        else { throw unavailable }
        guard Set(rows.filter { $0[2] == "1" }.map { $0[3] }).count >= 2 else {
            throw CacheFailure("Could not verify the same WhatsApp account from sent messages in two chats.")
        }
        let result = try read(rows)
        try run("COMMIT")
        committed = true
        return result
    }

    func archivedChats(from file: URL) throws -> Set<String> {
        try withOfficialChats(from: file) { rows in
            Set(rows.compactMap { $0[1] == "1" ? $0[0] : nil })
        }
    }

    func importPreviews(from file: URL) throws -> (count: Int, chats: Set<String>) {
        try withOfficialChats(from: file) { rows in
            let chats = Set(rows.map { $0[0] })
            let directory = open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard directory >= 0 else { throw CacheFailure("Cannot open WhatsApp for Mac’s media folder.") }
            defer { close(directory) }
            let matches = try run(
                """
                SELECT m.rowid,m.chat,i.ZXMPPTHUMBPATH
                FROM main.message m
                CROSS JOIN official.ZWAMESSAGE o ON o.ZSTANZAID=m.id
                JOIN official.ZWAMEDIAITEM i ON i.Z_PK=o.ZMEDIAITEM
                WHERE m.media=1 AND m.expires=0 AND length(m.id)>=16
                    AND o.ZISFROMME=json_extract(m.data,'$.mine')
                    AND json_extract(m.data,'$.kind')=CASE o.ZMESSAGETYPE WHEN 1 THEN 'image' WHEN 2 THEN 'video' END
                    AND json_extract(m.data,'$.ref')<>'' AND json_extract(m.data,'$.path') IS NULL
                    AND json_extract(m.data,'$.thumbnail') IS NULL AND i.ZXMPPTHUMBPATH LIKE 'Media/%'
                GROUP BY m.id HAVING count(*)=1
                """)
            var changed = Set<String>()
            var count = 0
            for row in matches where chats.contains(row[1]) {
                guard let data = Self.preview(row[2], in: directory) else { continue }
                try run(
                    "UPDATE main.message SET data=json_set(data,'$.thumbnail',?) WHERE rowid=?",
                    [data.base64EncodedString(), row[0]])
                changed.insert(row[1])
                count += 1
            }
            return (count, changed)
        }
    }

    private static func preview(_ path: String, in directory: Int32) -> Data? {
        guard path.hasPrefix("Media/"), !path.split(separator: "/").contains("..") else { return nil }
        let fd = openat(directory, "Message/" + path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let limit = 24 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= limit,
            let data = try? file.read(upToCount: limit + 1), data.count == info.st_size,
            let image = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(image),
            [UTType.jpeg, .png, .webP].contains(where: { $0.identifier == type as String }),
            let metadata = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
            let width = metadata[kCGImagePropertyPixelWidth] as? Int, (1...1024).contains(width),
            let height = metadata[kCGImagePropertyPixelHeight] as? Int, (1...1024).contains(height)
        else { return nil }
        return data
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
        case "star": m.starred = action.starred
        case "vote":
            guard let vote = action.vote else { return }
            m.poll?.record(vote, from: action.mine ? "me" : action.sender)
        case "reaction":
            var reactions = m.reactions ?? [:]
            reactions[action.mine ? "me" : action.sender] = action.text.isEmpty ? nil : action.text
            m.reactions = reactions
        case "edit":
            guard m.mine == action.mine, m.mine || m.sender == action.sender else { return }
            m.text = action.text
            m.card = action.card
            m.edited = true
        case "delete":
            guard m.mine == action.mine, m.mine || m.sender == action.sender else { return }
            discardMedia(m.path)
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
                if let target = m.target, ["reaction", "edit", "delete", "vote", "star"].contains(m.kind) {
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
                if let poll = m.poll, var existing = try message(m.chat, m.id) {
                    if existing.kind == "unsupported" {
                        existing.kind = "poll"
                        existing.text = m.text
                        existing.poll = poll
                    } else if existing.poll?.options == poll.options {
                        for (voter, vote) in poll.votes ?? [:] { existing.poll?.record(vote, from: voter) }
                    }
                    if existing.poll != nil { try update(existing) }
                    continue
                }
                try run(
                    "INSERT OR IGNORE INTO message VALUES(?,?,?,?,?,?,?,?,?)",
                    [
                        m.chat, m.id, String(m.time), String(m.expires ?? 0), m.preview.lowercased(),
                        (unread || m.unread == true) && !m.mine && m.chat != statusID ? "1" : "0",
                        m.starred == true ? "1" : "0",
                        m.media ? "1" : "0", json(m),
                    ])
                if sqlite3_changes(db) == 1 {
                    added.append(m)
                } else if m.media || m.card != nil, let old = try message(m.chat, m.id),
                    old.sender == m.sender, old.mine == m.mine, old.time == m.time, old.expires == m.expires,
                    old.kind == "unsupported", !old.text.hasPrefix("View once")
                {
                    m.starred = old.starred ?? m.starred
                    m.reactions = old.reactions
                    try update(m)
                }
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
        media: Bool = false, filter: MediaFilter = .all, limit: Int = 80, offset: Int = 0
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
        if media {
            if filter != .links { filters.append("media=1") }
            switch filter {
            case .all: break
            case .photos: filters.append("json_extract(data,'$.kind') IN ('image','sticker')")
            case .videos: filters.append("json_extract(data,'$.kind')='video'")
            case .audio: filters.append("json_extract(data,'$.kind') IN ('audio','voice')")
            case .documents: filters.append("json_extract(data,'$.kind')='document'")
            case .links: filters.append("(instr(body,'https://') OR instr(body,'http://') OR instr(body,'www.'))")
            }
        }
        args.append(String(limit))
        args.append(String(offset))
        let sql =
            "SELECT data FROM message WHERE " + filters.joined(separator: " AND ")
            + " ORDER BY time DESC,rowid DESC LIMIT ? OFFSET ?"
        return try run(sql, args).map { try decode($0[0]) }
    }

    // Keep an old quote or search hit in view without decoding all newer messages.
    func pageOffset(chat: String, around id: String) throws -> Int {
        let row = try run(
            """
            SELECT COUNT(*) FROM message WHERE chat=? AND (time,rowid)>=(
                SELECT time,rowid FROM message WHERE chat=? AND id=?)
            """, [chat, chat, id])
        let depth = Int(row[0][0]) ?? 0
        return depth > 80 ? depth - 40 : 0
    }

    func clearUnread(_ chat: String, through: Int) throws -> Bool {
        try run("UPDATE message SET unread=0 WHERE chat=? AND unread=1 AND time<=?", [chat, String(through)])
        return sqlite3_changes(db) > 0
    }

    func markRead(_ chat: String, through: Int = .max) throws -> [String: [String]] {
        let items: [Message] = try run(
            "SELECT data FROM message WHERE chat=? AND unread=1 AND time<=?", [chat, String(through)]
        ).map {
            try decode($0[0])
        }
        if !items.isEmpty { _ = try clearUnread(chat, through: through) }
        return Dictionary(grouping: items, by: \.sender).mapValues { $0.map(\.id) }
    }

    func nextExpiry() throws -> Int? {
        try run("SELECT expires FROM message WHERE expires>0 ORDER BY expires LIMIT 1").first.flatMap { Int($0[0]) }
    }

    func expire(at timestamp: Int = now) throws -> Set<String> {
        let due = try run(
            "SELECT chat,json_extract(data,'$.path') FROM message WHERE expires>0 AND expires<=?", [String(timestamp)])
        for row in due where !row[1].isEmpty { discardMedia(row[1]) }
        if !due.isEmpty { try run("DELETE FROM message WHERE expires>0 AND expires<=?", [String(timestamp)]) }
        try run("DELETE FROM deferred WHERE time<?", [String(timestamp - 86400)])
        return Set(due.map { $0[0] })
    }

    func discardMedia(_ path: String?) {
        guard let root, let path else { return }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        let media = root.appendingPathComponent("WhatsAppDevice/Media").resolvingSymlinksInPath().path
        if parent == media { try? FileManager.default.removeItem(at: url) }
    }
}
