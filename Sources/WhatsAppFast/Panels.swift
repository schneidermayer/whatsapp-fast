import SwiftUI
import UserNotifications

struct ChatActions: View {
    @ObservedObject var store: Store
    let id: String
    var body: some View {
        let archived = store.prefs.archived.contains(id)
        let pinned = store.prefs.pinned.contains(id)
        let unread = store.hasUnread(id)
        Button(unread ? "Mark as read" : "Mark as unread", systemImage: unread ? "envelope.open" : "envelope") {
            store.markRead(id, unread)
        }
        Button(archived ? "Unarchive" : "Archive", systemImage: "archivebox") { store.archive(id, !archived) }
        if !archived {
            Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") { store.pin(id, !pinned) }
        }
        if store.prefs.muted.contains(id) {
            Button("Unmute", systemImage: "bell") { store.mute(id, until: 0) }
        } else {
            Menu("Mute", systemImage: "bell.slash") {
                Button("8 hours") { store.mute(id, until: now + 8 * 3600) }
                Button("1 week") { store.mute(id, until: now + 7 * 86400) }
                Button("Always") { store.mute(id, until: -1) }
            }
        }
        Button("Chat info", systemImage: "info.circle") { store.panel = .info(id) }
    }
}

struct PreferencesView: View {
    @ObservedObject var store: Store
    @State private var unlink = false
    var body: some View {
        VStack {
            HStack {
                Text("Settings").font(.title2.bold())
                Spacer()
                Button("Done") { store.panel = nil }.keyboardShortcut(.cancelAction)
            }.padding()
            Form {
                Section("On this Mac") {
                    Toggle("Share online and typing activity", isOn: $store.prefs.presence)
                    Toggle("Send read receipts", isOn: $store.prefs.receipts)
                    Toggle(
                        "Automatically download small photos and stickers",
                        isOn: Binding(
                            get: { store.prefs.downloadPreviews == true }, set: { store.prefs.downloadPreviews = $0 }))
                    Toggle("Notify me about messages and calls", isOn: $store.prefs.notifications)
                        .disabled(store.demo || Bundle.main.bundleIdentifier == nil)
                        .onChange(of: store.prefs.notifications) {
                            if store.prefs.notifications {
                                Task {
                                    let ok = try? await UNUserNotificationCenter.current().requestAuthorization(
                                        options: [.alert, .sound])
                                    if ok != true {
                                        store.prefs.notifications = false
                                        store.error = "Allow notifications in System Settings."
                                    }
                                }
                            }
                        }
                }
                Section("Linked device") {
                    Text(store.demo ? "Demo · offline" : store.user).textSelection(.enabled)
                    Text("This unofficial client saves messages, media and device keys locally.")
                        .font(.callout).foregroundStyle(.secondary)
                    if !store.demo {
                        VStack(alignment: .leading) {
                            Button("Import archived chats from WhatsApp for Mac") { store.importArchivedChats() }
                            Text(store.archiveImport ?? "Adds matching chats to this Mac’s archive only.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading) {
                            Button("Import media previews from WhatsApp for Mac") { store.importPreviews() }
                            Text(store.previewImport ?? "Copies small previews of matching photos and videos.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Button("Log out…", role: .destructive) { unlink = true }.disabled(store.demo || !store.online)
                }
            }.formStyle(.grouped)
        }.frame(width: 450, height: 500)
            .onChange(of: store.prefs) { old, _ in store.preferencesChanged(from: old) }
            .confirmationDialog("Unlink this device and remove its local chat cache?", isPresented: $unlink) {
                Button("Log out", role: .destructive) {
                    store.panel = nil
                    store.send(Request(type: "logout"))
                }
            }
    }
}

enum MessageTimer: Int, CaseIterable {
    case off = 0
    case day = 86400
    case week = 604800
    case ninetyDays = 7_776_000

    var title: String {
        switch self {
        case .off: "Off"
        case .day: "24 hours"
        case .week: "7 days"
        case .ninetyDays: "90 days"
        }
    }
}

struct InfoView: View {
    @ObservedObject var store: Store
    let chat: String
    @State private var rename = ""
    @State private var adding = false
    @State private var action: Request?

    private var admins: [String] { store.contacts[chat]?.admins ?? [] }
    private var manager: Bool { admins.contains(store.user) }
    private var members: [String] { store.contacts[chat]?.members ?? [] }

    private func request(_ kind: String, _ person: String? = nil) {
        action = Request(
            type: "groupAction", chat: chat, text: kind == "rename" ? rename : nil,
            kind: kind, members: person.map { [$0] })
    }

    private var prompt: String {
        guard let action else { return "" }
        if let seconds = action.timer, let timer = MessageTimer(rawValue: seconds) {
            return timer == .off
                ? "Turn off disappearing messages for new messages in this chat?"
                : "Make new messages disappear for everyone in this chat after \(timer.title)?"
        }
        let person = action.members?.first.map(store.name) ?? ""
        switch action.kind {
        case "leave": return "Leave this group?"
        case "rename": return "Rename group to “" + rename + "”?"
        case "promote": return "Make " + person + " a group admin?"
        case "demote": return "Remove admin rights from " + person + "?"
        case "remove": return "Remove " + person + " from the group?"
        default: return "Add " + person + " to the group?"
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            Avatar(store: store, jid: chat, size: 72)
            Text(store.name(chat)).font(.title2.bold())
            if let number = CallDestination.phone(chat) { Text("+" + number).textSelection(.enabled) }
            CallButtons(store: store, chat: chat, expanded: true)
            Button("Media, links and files") { store.browseMedia(in: chat) }
                .accessibilityIdentifier("chat.media")
            if chat != store.user && store.contacts[chat]?.members != [] {
                Picker(
                    "Disappearing messages",
                    selection: Binding(
                        get: { store.timers[chat] ?? 0 },
                        set: { action = Request(type: "timer", chat: chat, timer: $0) }
                    )
                ) {
                    ForEach(MessageTimer.allCases, id: \.self) { timer in
                        Text(timer.title).tag(timer.rawValue)
                    }
                }
                .accessibilityIdentifier("disappearingMessages")
                .disabled(!store.online || store.pending.values.contains { $0.type == "timer" && $0.chat == chat })
            }
            if chat.hasSuffix("@g.us") {
                if manager {
                    HStack {
                        TextField("New group name", text: $rename)
                        Button("Rename") { request("rename") }.disabled(
                            rename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                HStack {
                    Text("\(members.count) members").font(.headline)
                    Spacer()
                    if manager { Button("Add member…") { adding = true } }
                }
                List(members, id: \.self) { id in
                    HStack {
                        Button {
                            store.open(id)
                        } label: {
                            HStack {
                                Avatar(store: store, jid: id, size: 32)
                                Text(store.name(id))
                                Spacer()
                            }
                        }.buttonStyle(.plain)
                        if admins.contains(id) { Text("Admin").font(.caption).foregroundStyle(Color.jade) }
                        if id != store.user && manager {
                            Menu {
                                if admins.contains(id) {
                                    Button("Dismiss as admin…") { request("demote", id) }
                                } else {
                                    Button("Make admin…") { request("promote", id) }
                                }
                                Button("Remove…", role: .destructive) { request("remove", id) }
                            } label: {
                                Image(systemName: "ellipsis")
                            }.menuStyle(.borderlessButton).fixedSize()
                        }
                    }
                }.frame(height: 168)
                if !members.isEmpty { Button("Leave group…", role: .destructive) { request("leave") } }
            }
            Button("Done") { store.panel = nil }.keyboardShortcut(.cancelAction)
        }.padding(24).frame(width: 410)
            .popover(isPresented: $adding) {
                List(
                    store.contacts.values.filter { !$0.group && !members.contains($0.id) && $0.id != store.user }
                        .sorted { $0.name < $1.name }
                ) { c in
                    Button(c.name) {
                        adding = false
                        request("add", c.id)
                    }.buttonStyle(.plain)
                }.frame(width: 260, height: 240)
            }
            .confirmationDialog(
                prompt, isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }),
                titleVisibility: .visible, presenting: action
            ) { command in
                Button("Confirm") {
                    store.send(command)
                    store.panel = nil
                }.disabled(!store.online)
            }
    }
}

struct RecipientView: View {
    @ObservedObject var store: Store
    let panel: Panel
    @State private var search = ""
    @State private var members = Set<String>()
    @State private var title = ""
    @State private var group = false
    init(store: Store, panel: Panel) {
        self.store = store
        self.panel = panel
        if case .group = panel { _group = State(initialValue: true) }
    }

    private var forwarding: [Message]? {
        if case .forward(let m) = panel { return m }
        return nil
    }
    static func phoneID(_ value: String) -> String? {
        let stripped = value.filter { !" -()".contains($0) }
        let digits = stripped.hasPrefix("+") ? String(stripped.dropFirst()) : stripped
        let jid = digits + "@s.whatsapp.net"
        return CallDestination.phone(jid) == nil ? nil : jid
    }
    private var candidates: [String] {
        let recent = [store.user] + store.chats.map(\.id)
        var seen = Set<String>()
        func eligible(_ id: String) -> Bool {
            !id.isEmpty && id != statusID && seen.insert(id).inserted
                && store.contacts[id]?.members != [] && store.contacts[id]?.community != id
                && (!group || (id != store.user && !id.hasSuffix("@g.us")))
                && (search.isEmpty || store.name(id).localizedCaseInsensitiveContains(search) || id.contains(search))
        }
        var result = recent.filter(eligible)
        result += store.contacts.keys.filter(eligible).sorted {
            store.name($0).localizedStandardCompare(store.name($1)) == .orderedAscending
        }
        if let number = Self.phoneID(search), !result.contains(number), !group || number != store.user {
            result.insert(number, at: 0)
        }
        return result
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button("Cancel") { store.panel = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Text(group ? "New group" : forwarding == nil ? "New chat" : "Forward to").font(.headline)
                Spacer()
                if group {
                    Button("Create") {
                        store.send(Request(type: "createGroup", text: title, members: Array(members)))
                        store.panel = nil
                    }.disabled(
                        members.isEmpty || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !store.online)
                } else if let messages = forwarding {
                    Button("Forward") { store.forward(messages, to: members) }
                        .disabled(members.isEmpty || !store.online)
                        .accessibilityIdentifier("forward.confirm")
                } else {
                    Button("New group") {
                        group = true
                        search = ""
                    }
                }
            }
            if group {
                TextField("Group name", text: $title)
                Text("\(members.count) selected").foregroundStyle(.secondary)
            }
            if let messages = forwarding {
                HStack {
                    if let m = messages.first, messages.count == 1 {
                        if m.media { Thumbnail(message: m, size: 36) }
                        Text(m.preview).lineLimit(2)
                    } else {
                        Text("\(messages.count) messages")
                    }
                    Spacer()
                    Text("\(members.count) / \(Forwarding.limit(messages))").foregroundStyle(.secondary)
                }
                if !members.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(members.sorted(), id: \.self) { id in
                                Button {
                                    members.remove(id)
                                } label: {
                                    Label(store.name(id), systemImage: "xmark.circle.fill")
                                }
                            }
                        }
                    }.fixedSize(horizontal: false, vertical: true)
                }
            }
            TextField("Search or enter an international number", text: $search).textFieldStyle(.roundedBorder)
            List(candidates, id: \.self) { id in
                Button {
                    if group || forwarding != nil {
                        if !members.insert(id).inserted { members.remove(id) }
                    } else {
                        store.open(id)
                    }
                } label: {
                    HStack {
                        Avatar(store: store, jid: id, size: 35)
                        Text(store.name(id))
                        Spacer()
                        if members.contains(id) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.jade)
                        }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityIdentifier("recipient." + id)
                    .disabled(forwarding.map { !Forwarding.canSelect(id, in: members, for: $0) } ?? false)
            }
        }.padding().frame(width: 408, height: 490)
    }
}
