import SwiftUI
import UserNotifications

enum SectionID: String, CaseIterable {
    case chats = "Chats"
    case updates = "Updates"
    case communities = "Communities"
    case calls = "Calls"
    case media = "Media"
    case archived = "Archived"
    case starred = "Starred"

    var showsConversation: Bool { self != .calls && self != .updates }

    var icon: String {
        switch self {
        case .chats: "bubble.left.and.bubble.right"
        case .updates: "circle.dashed"
        case .communities: "person.3"
        case .calls: "phone"
        case .media: "photo.on.rectangle"
        case .archived: "archivebox"
        case .starred: "star"
        }
    }
}

enum Panel: Identifiable {
    case newChat, group, settings
    case forward([Message])
    case info(String)
    case poll(String)
    case status
    var id: String {
        switch self {
        case .newChat: "chat"
        case .group: "group"
        case .settings: "settings"
        case .forward: "forward"
        case .info(let jid): "info-" + jid
        case .poll(let jid): "poll-" + jid
        case .status: "status"
        }
    }
}

struct Preferences: Codable, Equatable {
    var pinned = Set<String>()
    var archived = Set<String>()
    var muted = Set<String>()
    var mutedUntil: [String: Int]?
    var markedUnread: Set<String>?
    var autoUnarchive: Bool?
    var downloadPreviews: Bool?
    var presence = true
    var receipts = true
    var notifications = false
}

@MainActor
final class Store: ObservableObject {
    @Published var section = SectionID.chats { didSet { searchLimit = 200 } }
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
    @Published var mediaFilter = MediaFilter.all { didSet { searchLimit = 200 } }
    @Published var mediaChat: String? { didSet { searchLimit = 200 } }
    @Published var typing = [String: String]()
    @Published var timers = [String: Int]()
    @Published var pending = [String: Request]()
    @Published var failed = [String: Request]()
    @Published var prefs = Preferences()
    @Published var archiveImport: String?
    @Published var previewImport: String?
    @Published var quote: Message?
    @Published var edit: Message?
    @Published var jump: String?
    @Published var find = false
    @Published var query = "" { didSet { searchLimit = 200 } }
    @Published var chatQuery = ""
    @Published var avatarURLs = [String: URL]()
    private(set) var drafts = [String: String]()
    private var draftsChanged = false
    var limit = 80
    private var historyTarget: String?
    @Published private(set) var hasNewerMessages = false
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
    var unread: Int {
        chats.reduce(0) { $0 + (prefs.muted.contains($1.id) || prefs.archived.contains($1.id) ? 0 : $1.unread) }
    }

    init(demo: Bool) { self.demo = demo }

    static func resolveDataDirectory(
        in appSupport: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        let base =
            try appSupport
            ?? fileManager.url(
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
            let expiry = try db.nextExpiry()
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
                store.scheduleExpiry(expiry)
                store.merge(chats, changed: [])
                if store.demo {
                    store.state = "online"
                    if let first = store.chats.first { store.open(first.id) }
                } else {
                    store.connect()
                }
            }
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
        failed.merge(pending.filter { $0.value.kind != "preview" }) { _, new in new }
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
        updateBadge()
    }

    private func updateBadge() {
        guard !demo else { return }
        let count = unread
        NSApp.dockTile.badgeLabel = count == 0 ? nil : String(count)
    }

    func sectionChanged() {
        if section.showsConversation, let selected {
            read(selected)
        } else {
            stopTyping()
        }
    }

    func preferencesChanged(from old: Preferences) {
        guard
            old.presence != prefs.presence || old.receipts != prefs.receipts || old.notifications != prefs.notifications
                || old.downloadPreviews != prefs.downloadPreviews
        else { return }
        save("prefs", prefs)
        guard old.presence != prefs.presence else { return }
        if !prefs.presence { stopTyping() }
        if online { bridge?.send(Request(type: "presence", active: active && prefs.presence)) }
    }

    func active(_ value: Bool) {
        active = value
        if !value { stopTyping() }
        if online { bridge?.send(Request(type: "presence", active: value && prefs.presence)) }
        if value, let selected, section.showsConversation { read(selected) }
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
        if section != .communities || contacts[jid]?.community == nil {
            section = prefs.archived.contains(jid) ? .archived : .chats
        }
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
        if !results.isEmpty { results = [] }
        limit = 80
        historyTarget = target?.id
        jump = target?.id
        if jid.hasSuffix("@g.us"), online, contacts[jid]?.members == nil {
            bridge?.send(Request(type: "members", chat: jid))
        }
        read(jid)
        loadThread()
    }

    func locate(_ chat: String, id: String) {
        storage { db in
            let target = try db.message(chat, id)
            return { s in
                guard s.selected == chat else { return }
                if let target {
                    s.open(chat, at: target)
                } else {
                    s.error = "The original message is not available on this device."
                }
            }
        }
    }

    func loadThread() {
        guard let selected else { return }
        let search = chatQuery
        let count = limit
        let target = historyTarget
        storage { db in
            let offset = try target.map { try db.pageOffset(chat: selected, around: $0) } ?? 0
            let rows = try db.list(chat: selected, search: search, limit: count, offset: offset)
            return { s in
                guard s.selected == selected, s.chatQuery == search, s.historyTarget == target else { return }
                if offset == 0 { s.historyTarget = nil }
                if s.hasNewerMessages != (offset > 0) { s.hasNewerMessages = offset > 0 }
                s.thread = rows.reversed()
                if let id = s.jump, !rows.contains(where: { $0.id == id }) {
                    s.jump = nil
                    s.error = "The original message is not available on this device."
                }
            }
        }
    }

    func searchThread() {
        historyTarget = nil
        jump = nil
        limit = 80
        loadThread()
    }

    func browseMedia(in chat: String? = nil) {
        panel = nil
        mediaFilter = .all
        mediaChat = chat
        section = .media
        query = ""
        search()
    }

    private(set) var searchLimit = 200

    func search(more: Bool = false) {
        if more { searchLimit += 200 }
        let count = searchLimit
        let tab = section
        let term = query
        let scope = tab == .media ? mediaChat : nil
        let filter = mediaFilter
        guard tab == .media || tab == .starred || !term.isEmpty else {
            results = []
            return
        }
        storage { db in
            let rows = try db.list(
                chat: scope, search: term, starred: tab == .starred,
                media: tab == .media, filter: filter, limit: count)
            return { s in
                guard s.query == term, s.section == tab, s.searchLimit == count,
                    tab != .media || (s.mediaChat == scope && s.mediaFilter == filter)
                else { return }
                s.results = rows
            }
        }
    }

    func hasUnread(_ id: String) -> Bool {
        (summaries[id]?.unread ?? 0) > 0 || prefs.markedUnread?.contains(id) == true
    }

    func markRead(_ id: String, _ read: Bool) {
        guard let last = summaries[id]?.message.time else { return }
        if read && online { readMessages(id, through: last) }
        send(Request(type: "markRead", chat: id, active: read, time: last))
    }

    private func read(_ chat: String) {
        guard active && online else { return }
        if prefs.markedUnread?.contains(chat) == true {
            markRead(chat, true)
        } else {
            readMessages(chat)
        }
    }

    private func readMessages(_ chat: String, through: Int = .max) {
        storage { db in
            let grouped = try db.markRead(chat, through: through)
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

    // Wake at the next deadline, or daily to prune unmatched edits and reactions.
    private func scheduleExpiry(_ seconds: Int?) {
        let mute = prefs.mutedUntil?.values.min() ?? .max
        let date = Date(timeIntervalSince1970: Double(min(seconds ?? .max, mute, now + 86400)))
        if let expiryTimer, expiryTimer.isValid, expiryTimer.fireDate <= date { return }
        expiryTimer?.invalidate()
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.expire() }
        }
        expiryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func expire() {
        if let mutes = prefs.mutedUntil {
            let expired = mutes.compactMap { $1 <= now ? ChatSetting(chat: $0, mutedUntil: 0) : nil }
            if !expired.isEmpty { applySettings(expired) }
        }
        storage { db in
            let changed = try db.expire()
            let next = try db.nextExpiry()
            return { s in
                s.scheduleExpiry(next)
                if let quote = s.quote, (quote.expires ?? .max) <= now { s.quote = nil }
                if let edit = s.edit, (edit.expires ?? .max) <= now { s.edit = nil }
                if case .forward(let items) = s.panel, items.contains(where: { ($0.expires ?? .max) <= now }) {
                    s.panel = nil
                    s.error = "A selected message has disappeared."
                }
                for (id, r) in s.failed where (r.message?.expires ?? .max) <= now { s.failed[id] = nil }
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
            let next = added.lazy.compactMap(\.expires).min()
            return { s in
                if let next { s.scheduleExpiry(next) }
                s.refresh(changed)
                let unknown = added.filter { !$0.mine && !$0.name.isEmpty && s.contacts[$0.sender] == nil }
                if !unknown.isEmpty {
                    var updated = s.contacts
                    for m in unknown { updated[m.sender] = Contact(id: m.sender, name: m.name) }
                    s.contacts = updated
                    s.scheduleMetadata()
                }
                guard !history else { return }
                if s.prefs.autoUnarchive == true {
                    let moved = added.compactMap { m in
                        s.prefs.archived.contains(m.chat) && !m.mine ? ChatSetting(chat: m.chat, archived: false) : nil
                    }
                    if !moved.isEmpty { s.applySettings(moved) }
                }
                if let id = s.selected, changed.contains(id), s.section.showsConversation {
                    s.read(id)
                }
                for m in added where !m.mine && m.chat != statusID {
                    s.typing[m.chat] = nil
                    if !s.active || m.chat != s.selected || !s.section.showsConversation {
                        s.notify(m.chat, body: "New message")
                    }
                }
            }
        }
    }

    private func notify(_ chat: String, body: String) {
        guard prefs.notifications, !demo, !prefs.muted.contains(chat), !prefs.archived.contains(chat),
            Bundle.main.bundleIdentifier != nil
        else {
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
                mediaChat = nil
                drafts = [:]
                draftsChanged = false
                prefs = Preferences()
                archiveImport = nil
                previewImport = nil
                pending = [:]
                failed = [:]
                requested = []
                avatarURLs = [:]
                typing = [:]
                timers = [:]
                hasNewerMessages = false
                historyTarget = nil
                jump = nil
                find = false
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
            failed.merge(pending.filter { $0.value.kind != "preview" }) { _, new in new }
            pending.removeAll()
        case "contacts":
            var people = contacts
            for var contact in e.contacts ?? [] {
                if contact.members == nil {
                    contact.members = people[contact.id]?.members
                    contact.admins = people[contact.id]?.admins
                    contact.community = people[contact.id]?.community
                }
                if contact.name.isEmpty { contact.name = people[contact.id]?.name ?? "" }
                people[contact.id] = contact
            }
            contacts = people
            scheduleMetadata()
        case "timers":
            guard let updates = e.timers else { return }
            if e.history == true {
                timers = updates
            } else {
                for (id, seconds) in updates { timers[id] = seconds > 0 ? seconds : nil }
            }
        case "messages": ingest(e.messages ?? [], history: e.history == true)
        case "settings": applySettings(e.settings ?? [])
        case "autoUnarchive":
            guard let active = e.active, prefs.autoUnarchive != active else { return }
            prefs.autoUnarchive = active
            save("prefs", prefs)
        case "markRead":
            guard let read = e.active, let through = e.time, through > 0 else { return }
            applySettings([ChatSetting(chat: chat, markedUnread: !read)])
            if read {
                storage { db in
                    let changed = try db.clearUnread(chat, through: through)
                    return { if changed { $0.refresh([chat]) } }
                }
            }
        case "star":
            guard let id = e.id, let starred = e.active else { return }
            ingest(
                [Message(chat: chat, sender: user, mine: true, kind: "star", target: id, starred: starred)],
                history: true)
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
                    guard var m = try db.message(chat, id), m.kind != "delete", (m.expires ?? .max) > now else {
                        if e.type == "media" { db.discardMedia(e.path) }
                        continue
                    }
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
            if operation?.kind == "preview" { return }
            if e.type == "error" {
                error = e.text ?? "The operation failed."
                if let operation, (operation.message?.expires ?? .max) > now { failed[key] = operation }
            } else if operation?.type == "createGroup", !chat.isEmpty {
                open(chat)
            } else if operation?.type == "groupAction", operation?.kind == "leave", let id = operation?.chat {
                contacts[id]?.members = []
                contacts[id]?.admins = []
                applySettings([ChatSetting(chat: id, archived: true)])
                scheduleMetadata()
                if selected == id { selected = nil }
            }
        default: break
        }
    }

    func star(_ m: Message) {
        send(Request(type: "star", chat: m.chat, message: m, active: m.starred != true))
    }

    func archive(_ id: String, _ active: Bool) {
        send(Request(type: "archive", chat: id, active: active, time: summaries[id]?.message.time))
    }

    func pin(_ id: String, _ active: Bool) {
        send(Request(type: "pin", chat: id, active: active))
    }

    func mute(_ id: String, until: Int) {
        send(Request(type: "mute", chat: id, active: until != 0, time: until))
    }

    private func officialDatabase() -> URL? {
        guard !demo, !user.isEmpty else { return nil }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Group Containers/group.net.whatsapp.WhatsApp.shared", isDirectory: true)

        // macOS may require explicit access to the app group, including SQLite's WAL and the media directory.
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.directoryURL = folder
        picker.prompt = "Choose"
        picker.message = "Choose group.net.whatsapp.WhatsApp.shared to read matching data from WhatsApp for Mac."
        guard picker.runModal() == .OK, let chosen = picker.url else { return nil }
        return chosen.appendingPathComponent("ChatStorage.sqlite")
    }

    func importPreviews() {
        guard let file = officialDatabase() else { return }
        previewImport = "Checking matching photos and videos…"
        storage { db in
            do {
                let result = try db.importPreviews(from: file)
                return { store in
                    if !result.chats.isEmpty { store.refresh(result.chats) }
                    store.previewImport = "Added \(result.count) previews on this Mac."
                }
            } catch {
                return { $0.previewImport = error.localizedDescription }
            }
        }
    }

    func importArchivedChats() {
        guard let file = officialDatabase() else { return }
        archiveImport = "Checking matching chats…"
        storage { db in
            do {
                let ids = try db.archivedChats(from: file)
                return { store in
                    let added = ids.subtracting(store.prefs.archived)
                    store.applySettings(added.map { ChatSetting(chat: $0, archived: true) })
                    store.archiveImport = "Archived \(added.count) more chats on this Mac."
                }
            } catch {
                return { $0.archiveImport = error.localizedDescription }
            }
        }
    }

    private func applySettings(_ rows: [ChatSetting]) {
        var updated = prefs
        for item in rows {
            let id = item.chat
            if let marked = item.markedUnread {
                if marked {
                    if updated.markedUnread == nil { updated.markedUnread = [] }
                    updated.markedUnread?.insert(id)
                } else {
                    updated.markedUnread?.remove(id)
                }
            }
            if let archived = item.archived {
                if archived { updated.archived.insert(id) } else { updated.archived.remove(id) }
            }
            if updated.archived.contains(id) || item.pinned == false {
                updated.pinned.remove(id)
            } else if item.pinned == true {
                updated.pinned.insert(id)
            }
            if let until = item.mutedUntil {
                if until < 0 || until > now { updated.muted.insert(id) } else { updated.muted.remove(id) }
                if until > now {
                    if updated.mutedUntil == nil { updated.mutedUntil = [:] }
                    updated.mutedUntil?[id] = until
                } else {
                    updated.mutedUntil?[id] = nil
                }
            }
        }
        guard updated != prefs else { return }
        if let id = selected, section == .chats || section == .archived,
            updated.archived.contains(id) != prefs.archived.contains(id)
                || (updated.markedUnread?.contains(id) == true && prefs.markedUnread?.contains(id) != true)
        {
            stopTyping()
            flushDrafts()
            selected = nil
            thread = []
            edit = nil
            quote = nil
        }
        let reorder = updated.pinned != prefs.pinned
        prefs = updated
        save("prefs", prefs)
        if reorder { sortChats() } else { updateBadge() }
        if let next = prefs.mutedUntil?.values.min() { scheduleExpiry(next) }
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
        return folder.appendingPathComponent("Recording-\(UUID().uuidString).caf")
    }

    func send(_ r: Request) {
        if r.type == "send" || r.type == "poll", let chat = selected, r.chat == chat, hasNewerMessages || find {
            open(chat)
        }
        if r.type != "download" { stopTyping() }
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
