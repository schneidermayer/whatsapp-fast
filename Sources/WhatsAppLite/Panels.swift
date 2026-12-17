import SwiftUI
import UserNotifications

struct ChatActions: View {
    @ObservedObject var store: Store
    let id: String
    var body: some View {
        Button(store.prefs.pinned.contains(id) ? "Unpin" : "Pin") { toggle(\.pinned) }
        Button(store.prefs.muted.contains(id) ? "Unmute" : "Mute") { toggle(\.muted) }
        Button(store.prefs.archived.contains(id) ? "Unarchive" : "Archive") { toggle(\.archived) }
        Button("Chat info") { store.panel = .info(id) }
    }
    private func toggle(_ key: WritableKeyPath<Preferences, Set<String>>) {
        if store.prefs[keyPath: key].contains(id) {
            store.prefs[keyPath: key].remove(id)
        } else {
            store.prefs[keyPath: key].insert(id)
        }
        store.preferencesChanged()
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
                    Text(
                        "This unofficial client saves messages, media and device keys locally. Pin, mute, archive and stars apply on this Mac."
                    )
                    .font(.callout).foregroundStyle(.secondary)
                    Button("Log out…", role: .destructive) { unlink = true }.disabled(store.demo || !store.online)
                }
            }.formStyle(.grouped)
        }.frame(width: 430, height: 425)
            .onChange(of: store.prefs) { store.preferencesChanged() }
            .confirmationDialog("Unlink this device and remove its local chat cache?", isPresented: $unlink) {
                Button("Log out", role: .destructive) {
                    store.panel = nil
                    store.send(Request(type: "logout"))
                }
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
    @State private var selected: String?

    private var forwarding: Message? {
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
        let ids = Set(store.contacts.keys).union(store.chats.map(\.id)).union([store.user])
        var result = ids.filter { id in
            !id.isEmpty && (!group || (id != store.user && !id.hasSuffix("@g.us")))
                && (search.isEmpty || store.name(id).localizedCaseInsensitiveContains(search) || id.contains(search))
        }.sorted { store.name($0).localizedStandardCompare(store.name($1)) == .orderedAscending }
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
                } else if let m = forwarding {
                    Button("Forward") {
                        guard let selected else { return }
                        store.send(Request(type: "forward", chat: selected, message: m))
                        store.open(selected)
                    }.disabled(selected == nil || !store.online)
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
            TextField("Search or enter an international number", text: $search).textFieldStyle(.roundedBorder)
            List(candidates, id: \.self) { id in
                Button {
                    if group {
                        if !members.insert(id).inserted { members.remove(id) }
                    } else if forwarding != nil {
                        selected = id
                    } else {
                        store.open(id)
                    }
                } label: {
                    HStack {
                        Avatar(store: store, jid: id, size: 35)
                        Text(store.name(id))
                        Spacer()
                        if members.contains(id) || selected == id {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.jade)
                        }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.padding().frame(width: 408, height: 490)
    }
}
