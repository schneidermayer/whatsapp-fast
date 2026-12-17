import SwiftUI
import UserNotifications

enum SectionID: String, CaseIterable {
    case chats = "Chats"
    case updates = "Updates"
    case groups = "Groups"
    case calls = "Calls"
    case media = "Media"
    case archived = "Archived"
    case starred = "Starred"

    var icon: String {
        switch self {
        case .chats: "bubble.left.and.bubble.right"
        case .updates: "circle.dashed"
        case .groups: "person.3"
        case .calls: "phone"
        case .media: "photo.on.rectangle"
        case .archived: "archivebox"
        case .starred: "star"
        }
    }
}

enum Panel: Identifiable {
    case newChat, group, settings
    case forward(Message)
    case info(String)
    case status
    var id: String {
        switch self {
        case .newChat: "chat"
        case .group: "group"
        case .settings: "settings"
        case .forward(let m): "forward-" + m.key
        case .info(let jid): "info-" + jid
        case .status: "status"
        }
    }
}

struct Preferences: Codable, Equatable {
    var pinned = Set<String>()
    var archived = Set<String>()
    var muted = Set<String>()
    var presence = true
    var receipts = true
    var notifications = false
}

@MainActor
final class Store: ObservableObject {
    @Published var section = SectionID.chats
    @Published var panel: Panel?
    @Published var error: String?
    @Published var state = "connecting"
    @Published var pairingText = ""
    @Published var user = ""
    @Published var contacts = [String: Contact]()
    @Published var calls = [CallRecord]()
    @Published var chats = [Summary]()
    @Published var statuses = [Message]()
    @Published var selected: String?
    @Published var thread = [Message]()
    @Published var results = [Message]()
    @Published var typing = [String: String]()
    @Published var pending = [String: Request]()
    @Published var failed = [String: Request]()
    @Published var prefs = Preferences()
    @Published var quote: Message?
    @Published var edit: Message?
    @Published var jump: String?
    @Published var find = false
    @Published var query = ""
    @Published var chatQuery = ""
    @Published var avatarURLs = [String: URL]()
    private(set) var drafts = [String: String]()
    private var draftsChanged = false
    var limit = 80
    let demo: Bool
    private var db: Database?
    private let queue = DispatchQueue(label: "wa.storage", qos: .userInitiated)
    private var bridge: Bridge?
    private var summaries = [String: Summary]()
    private var expiryTimer: Timer?
    private var typingUntil = [String: Int]()
    private var requested = Set<String>()
    private var refreshTask: Task<Void, Never>?
    private var dirty = Set<String>()
    private var generation = 0
    private var saveMetadataTask: Task<Void, Never>?
    private var sentTyping: String?
    private var typingStop: Task<Void, Never>?
    private var active = false
    private var root: URL?
    var online: Bool { state == "online" }
    var unread: Int { chats.reduce(0) { $0 + (prefs.muted.contains($1.id) ? 0 : $1.unread) } }

    init(demo: Bool) { self.demo = demo }

    static func resolveDataDirectory(
        in appSupport: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        let base = try appSupport ?? fileManager.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        let folder = base.appendingPathComponent("whatsapp-fast")
        if !fileManager.fileExists(atPath: folder.path) {
            for oldName in ["wahtsapp-fast", "wahtsapp-lite"] {
                let legacy = base.appendingPathComponent(oldName)
                if fileManager.fileExists(atPath: legacy.path) {
                    try fileManager.moveItem(at: legacy, to: folder)
                    break
                }
            }
        }
        return folder
    }

    func start(demoRoot: URL? = nil) throws {
        if !demo {
            let folder = try Self.resolveDataDirectory()
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            root = folder
        }
        let cache = try Database(root: demo ? demoRoot : root)
        db = cache
        if demo { try seed(cache) }
        storage { db in
            _ = try db.expire()
            let drafts: [String: String] = try db.load("drafts") ?? [:]
            let people: [String: Contact] = try db.load("contacts") ?? [:]
            let prefs: Preferences = try db.load("prefs") ?? Preferences()
            let calls: [CallRecord] = try db.load("calls") ?? []
            let user: String = try db.load("self") ?? ""
            let chats = try db.summaries()
            let statuses = try db.list(chat: statusID, limit: 500)
            return { store in
                store.drafts = drafts
                store.contacts = people
                store.prefs = prefs
                store.calls = calls
                store.user = user
                store.statuses = statuses
                store.merge(chats, changed: [])
                if store.demo {
                    store.state = "online"
                    if let first = store.chats.first { store.open(first.id) }
                } else {
                    store.connect()
                }
            }
        }
        expiryTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.expire() }
        }
    }

    private func connect() {
        guard let root else { return }
        let helper = Bridge()
        do {
            try helper.start(root: root) { [weak self, weak helper] event in
                DispatchQueue.main.async {
                    guard let self, self.bridge === helper else { return }
                    self.receive(event)
                }
            }
            bridge = helper
        } catch {
            state = "offline"
            self.error =
                "Unable to start the linked device. Build the helper with make bridge. " + error.localizedDescription
        }
    }

    func reconnect() {
        failed.merge(pending) { _, new in new }
        pending.removeAll()
        state = "connecting"
        if bridge == nil { connect() } else { bridge?.send(Request(type: "reconnect")) }
    }

    func stop() {
        expiryTimer?.invalidate()
        flushDrafts()
        flushMetadata()
        bridge?.stop()
        queue.sync {}
    }

    private typealias Commit = @MainActor (Store) -> Void
    private func storage(_ operation: @escaping (Database) throws -> Commit) {
        guard let db else { return }
        let token = generation
        queue.async { [weak self] in
            do {
                let commit = try operation(db)
                DispatchQueue.main.async {
                    if let self, token == self.generation { commit(self) }
                }
            } catch {
                DispatchQueue.main.async { self?.error = error.localizedDescription }
            }
        }
    }

    private func save<T: Encodable>(_ key: String, _ value: T) {
        storage { db in
            try db.save(key, value)
            return { _ in }
        }
    }

    func setDraft(_ text: String, for chat: String) {
        guard selected == chat, edit == nil else { return }
        drafts[chat] = text.isEmpty ? nil : text
        draftsChanged = true
    }

    private func flushDrafts() {
        guard draftsChanged else { return }
        save("drafts", drafts)
        draftsChanged = false
    }

    private func scheduleMetadata() {
        guard saveMetadataTask == nil else { return }
        saveMetadataTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { self?.flushMetadata() }
        }
    }

    private func flushMetadata() {
        guard let task = saveMetadataTask else { return }
        task.cancel()
        saveMetadataTask = nil
        save("contacts", contacts)
        save("calls", calls)
    }

    private func merge(_ rows: [Summary], changed: Set<String>) {
        for id in changed { summaries[id] = nil }
        for row in rows where row.id != statusID { summaries[row.id] = row }
        sortChats()
    }

    func sortChats() {
        let pinned = prefs.pinned
        chats = summaries.values.sorted { a, b in
            if pinned.contains(a.id) != pinned.contains(b.id) { return pinned.contains(a.id) }
            return a.message.time == b.message.time ? a.id < b.id : a.message.time > b.message.time
        }
        if !demo { NSApp.dockTile.badgeLabel = unread == 0 ? nil : String(unread) }
    }

    func sectionChanged() {
        if [.chats, .groups, .archived, .media, .starred].contains(section), let selected {
            read(selected)
        } else {
            stopTyping()
        }
    }

    func preferencesChanged() {
        save("prefs", prefs)
        sortChats()
        if !prefs.presence { stopTyping() }
        if online { bridge?.send(Request(type: "presence", active: active && prefs.presence)) }
    }

    func active(_ value: Bool) {
        active = value
        if !value { stopTyping() }
        if online { bridge?.send(Request(type: "presence", active: value && prefs.presence)) }
        if value, let selected, section == .chats || section == .groups || section == .archived { read(selected) }
    }

    func name(_ jid: String) -> String {
        if jid == user && !jid.isEmpty { return "You" }
        if let n = contacts[jid]?.name, !n.isEmpty { return n }
        if jid.hasSuffix("@s.whatsapp.net") { return "+" + jid.prefix(while: { $0 != "@" }) }
        if jid.hasSuffix("@g.us") { return "Group " + jid.prefix(while: { $0 != "@" }).suffix(5) }
        return jid.components(separatedBy: "@").first ?? jid
    }

    func avatar(_ jid: String) {
        guard !demo, online, !jid.isEmpty, requested.insert(jid).inserted else { return }
        bridge?.send(Request(type: "avatar", chat: jid))
    }

    func open(_ jid: String, at target: Message? = nil) {
        panel = nil
        if section != .groups || !jid.hasSuffix("@g.us") { section = prefs.archived.contains(jid) ? .archived : .chats }
        stopTyping()
        if selected != jid {
            flushDrafts()
            selected = jid
            quote = nil
            edit = nil
            thread = []
        }
        find = false
        chatQuery = ""
        query = ""
        limit = 80
        jump = target?.id
        if jid.hasSuffix("@g.us"), online, contacts[jid]?.members == nil {
            bridge?.send(Request(type: "members", chat: jid))
        }
        read(jid)
        loadThread(target: target)
    }

    func locate(_ chat: String, id: String) {
        storage { db in
            let target = try db.message(chat, id)
            return { s in
                if let target {
                    s.open(chat, at: target)
                } else {
                    s.error = "The original message is not available on this device."
                }
            }
        }
    }

    func loadThread(target: Message? = nil) {
        guard let selected else { return }
        let search = chatQuery
        let count = limit
        storage { db in
            let needed = try target.map { try db.depth($0) } ?? 0
            let rows = try db.list(chat: selected, search: search, limit: max(count, needed))
            return { s in
                guard s.selected == selected, s.chatQuery == search else { return }
                s.limit = max(s.limit, needed)
                s.thread = rows.reversed()
            }
        }
    }

    func search() {
        let tab = section
        let term = query
        guard tab == .media || tab == .starred || !term.isEmpty else {
            results = []
            return
        }
        storage { db in
            let rows = try db.list(search: term, starred: tab == .starred, media: tab == .media, limit: 200)
            return { s in if s.query == term, s.section == tab { s.results = rows } }
        }
    }

    private func read(_ chat: String) {
        guard active && online else { return }
        storage { db in
            let grouped = try db.markRead(chat)
            return { s in
                guard !grouped.isEmpty else { return }
                s.refresh([chat])
                guard s.prefs.receipts else { return }
                for (sender, ids) in grouped {
                    s.bridge?.send(Request(type: "read", chat: chat, sender: sender, ids: ids))
                }
            }
        }
    }

    private func expire() {
        storage { db in
            let changed = try db.expire()
            return { s in
                if let quote = s.quote, (quote.expires ?? .max) <= now { s.quote = nil }
                if let edit = s.edit, (edit.expires ?? .max) <= now { s.edit = nil }
                if !changed.isEmpty { s.refresh(changed) }
            }
        }
    }

    // Coalesce sync chunks and receipts into one list update per frame interval.
    private func refresh(_ ids: Set<String>) {
        dirty.formUnion(ids)
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(45))
            guard let self, !Task.isCancelled else { return }
            let changed = dirty
            dirty.removeAll()
            refreshTask = nil
            storage { db in
                let rows = try db.summaries(changed)
                let statuses = changed.contains(statusID) ? try db.list(chat: statusID, limit: 500) : nil
                return { s in
                    s.merge(rows, changed: changed)
                    if let statuses { s.statuses = statuses }
                    if let chat = s.selected, changed.contains(chat) { s.loadThread() }
                    if !s.query.isEmpty || [.media, .starred].contains(s.section) { s.search() }
                }
            }
        }
    }

    private func ingest(_ items: [Message], history: Bool) {
        storage { db in
            let added = try db.ingest(items, unread: !history)
            let changed = Set(items.map(\.chat))
            return { s in
                s.refresh(changed)
                let unknown = added.filter { !$0.mine && !$0.name.isEmpty && s.contacts[$0.sender] == nil }
                if !unknown.isEmpty {
                    var updated = s.contacts
                    for m in unknown { updated[m.sender] = Contact(id: m.sender, name: m.name) }
                    s.contacts = updated
                    s.scheduleMetadata()
                }
                guard !history else { return }
                if let id = s.selected, changed.contains(id), [.chats, .groups, .archived].contains(s.section) {
                    s.read(id)
                }
                for m in added where !m.mine && m.chat != statusID {
                    s.typing[m.chat] = nil
                    if !s.active || m.chat != s.selected || ![.chats, .groups, .archived].contains(s.section) {
                        s.notify(m.chat, body: "New message")
                    }
                }
            }
        }
    }

    private func notify(_ chat: String, body: String) {
        guard prefs.notifications, !demo, !prefs.muted.contains(chat), Bundle.main.bundleIdentifier != nil else {
            return
        }
        let content = UNMutableNotificationContent()
        content.title = name(chat)
        content.body = body
        content.sound = .default
        content.userInfo = ["chat": chat]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: chat, content: content, trigger: nil))
    }

    func receive(_ e: Event) {
        let chat = e.chat ?? ""
        let sender = e.sender ?? ""
        switch e.type {
        case "connection":
            state = e.state ?? "offline"
            pairingText = e.text ?? ""
            if let jid = e.`self`, !jid.isEmpty {
                user = jid
                save("self", jid)
            }
            if online { active(active) }
            if state == "loggedOut" || (state == "qr" && (!user.isEmpty || !chats.isEmpty)) {
                generation += 1
                refreshTask?.cancel()
                refreshTask = nil
                dirty = []
                storage { db in
                    try db.reset()
                    return { _ in }
                }
                user = ""
                selected = nil
                panel = nil
                calls = []
                contacts = [:]
                summaries = [:]
                statuses = []
                thread = []
                results = []
                drafts = [:]
                draftsChanged = false
                prefs = Preferences()
                pending = [:]
                failed = [:]
                requested = []
                avatarURLs = [:]
                typing = [:]
                query = ""
                chatQuery = ""
                quote = nil
                edit = nil
                sortChats()
            }
        case "stopped":
            bridge = nil
            state = "offline"
            pairingText = "The linked device stopped."
            failed.merge(pending) { _, new in new }
            pending.removeAll()
        case "contacts":
            var people = contacts
            for var contact in e.contacts ?? [] {
                if contact.members == nil {
                    contact.members = people[contact.id]?.members
                    contact.admins = people[contact.id]?.admins
                }
                if contact.name.isEmpty { contact.name = people[contact.id]?.name ?? "" }
                people[contact.id] = contact
            }
            contacts = people
            scheduleMetadata()
        case "messages": ingest(e.messages ?? [], history: e.history == true)
        case "avatar":
            if let path = e.path, !path.isEmpty {
                avatarURLs[chat] = URL(fileURLWithPath: path)
            } else {
                avatarURLs[chat] = nil
                requested.remove(chat)
            }
        case "media", "receipt":
            if let key = e.request { pending[key] = nil }
            storage { db in
                for id in e.ids ?? [e.id ?? ""] {
                    guard var m = try db.message(chat, id) else { continue }
                    if e.type == "media" { m.path = e.path } else if m.receipt != "read" { m.receipt = e.state }
                    try db.update(m)
                }
                return { $0.refresh([chat]) }
            }
        case "typing":
            typing[chat] = e.active == true ? sender : nil
            typingUntil[chat] = now + 6
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                if (self?.typingUntil[chat] ?? 0) <= now { self?.typing[chat] = nil }
            }
        case "call":
            guard let id = e.id else { return }
            let call = CallRecord(
                id: id, sender: sender, chat: chat.isEmpty ? sender : chat, video: e.video ?? false,
                time: e.time ?? now, state: e.state ?? "terminate", mine: e.mine ?? false)
            if let i = calls.firstIndex(where: { $0.id == id }) {
                calls[i] = calls[i].merging(call)
            } else {
                calls.append(call)
            }
            calls.sort { $0.time > $1.time }
            calls = Array(calls.prefix(200))
            scheduleMetadata()
            if e.history != true && call.ringing(at: Date()) { notify(call.chat, body: call.title) }
        case "error", "ack":
            let key = e.request ?? ""
            let operation = pending.removeValue(forKey: key)
            if e.type == "error" {
                error = e.text ?? "The operation failed."
                if let operation { failed[key] = operation }
            } else if operation?.type == "createGroup", !chat.isEmpty {
                open(chat)
            } else if operation?.type == "groupAction", operation?.kind == "leave", let id = operation?.chat {
                contacts[id]?.members = []
                contacts[id]?.admins = []
                prefs.archived.insert(id)
                preferencesChanged()
                scheduleMetadata()
                if selected == id { selected = nil }
            }
        default: break
        }
    }

    func star(_ m: Message) {
        storage { db in
            if var current = try db.message(m.chat, m.id) {
                current.starred = !(current.starred ?? false)
                try db.update(current)
            }
            return { $0.refresh([m.chat]) }
        }
    }

    func rejectCall(_ record: CallRecord) {
        bridge?.send(Request(type: "rejectCall", sender: record.sender, id: record.id))
    }

    func typingIn(_ chat: String) {
        guard online, !demo, prefs.presence else { return }
        if sentTyping != chat {
            stopTyping()
            sentTyping = chat
            bridge?.send(Request(type: "typing", chat: chat, active: true))
        }
        typingStop?.cancel()
        typingStop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.stopTyping() }
        }
    }

    func stopTyping() {
        typingStop?.cancel()
        if let chat = sentTyping { bridge?.send(Request(type: "typing", chat: chat, active: false)) }
        sentTyping = nil
    }

    func recordingURL() throws -> URL {
        let folder = root?.appendingPathComponent("WhatsAppDevice/Media") ?? FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder.appendingPathComponent("Recording-\(UUID().uuidString).m4a")
    }

    func send(_ r: Request) {
        stopTyping()
        if demo {
            simulate(r)
            return
        }
        guard online else {
            error = "Reconnect before sending."
            failed[r.request] = r
            return
        }
        pending[r.request] = r
        bridge?.send(r)
    }
}
