import SwiftUI

struct CallsView: View {
    @ObservedObject var store: Store
    @State private var selected: String?
    @State private var query = ""
    @State private var showingContacts = false
    @State private var showLinks = false

    private var contacts: [Contact] {
        store.contacts.values.filter {
            ($0.id.hasSuffix("@s.whatsapp.net") || $0.id.hasSuffix("@lid") || $0.group)
                && matches($0.id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func matches(_ jid: String) -> Bool {
        query.isEmpty || store.name(jid).localizedCaseInsensitiveContains(query)
            || CallDestination.phone(jid)?.contains(query) == true
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Calls").font(.title.bold())
                    Spacer()
                    Button {
                        showLinks = true
                    } label: {
                        Image(systemName: "link").font(.title3)
                    }
                    .buttonStyle(.plain)
                    .help("Join or create a call link")
                    .popover(isPresented: $showLinks) { CallLinks(store: store) }
                }
                .padding(.top, 14).padding(.horizontal)
                TextField(showingContacts ? "Search contacts" : "Search calls", text: $query)
                    .textFieldStyle(.roundedBorder).padding(.horizontal)
                Picker("Show", selection: $showingContacts) {
                    Text("Recent").tag(false)
                    Text("Contacts").tag(true)
                }.labelsHidden().pickerStyle(.segmented).padding(.horizontal)
                if showingContacts {
                    contactList
                } else {
                    recentList
                }
            }
            .frame(width: 320).background(Color.panel)
            Divider()
            if let selected {
                details(selected)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "phone").font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
                    Text("WhatsApp calls").font(.title2.weight(.medium))
                    Text(
                        "Choose a contact or group to continue in WhatsApp.\nUse the video call controls to share your screen."
                    )
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Join or create a call link") { showLinks = true }.buttonStyle(.link)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { if store.calls.isEmpty { showingContacts = true } }
    }

    private var contactList: some View {
        let entries = contacts
        return List {
            Section("Contacts and groups") {
                if entries.isEmpty {
                    Text(query.isEmpty ? "No contacts yet" : "No matching contacts").foregroundStyle(.secondary)
                }
                ForEach(entries, id: \.id) { row($0.id) }
            }
        }.listStyle(.inset)
    }

    private var recentList: some View {
        var seen = Set<String>()
        let entries = store.calls.filter { seen.insert($0.chat).inserted && matches($0.chat) }
        return List {
            if entries.isEmpty {
                Text(query.isEmpty ? "No recent calls" : "No matching calls").foregroundStyle(.secondary)
            }
            ForEach(entries) { row($0.chat, call: $0) }
        }.listStyle(.inset)
    }

    private func row(_ chat: String, call: CallRecord? = nil) -> some View {
        Button {
            selected = chat
        } label: {
            HStack(spacing: 10) {
                Avatar(store: store, jid: chat, size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.name(chat)).fontWeight(.medium).lineLimit(1)
                        .foregroundStyle(call?.state == "missed" && call?.mine == false ? Color.red : Color.primary)
                    if let call {
                        HStack(spacing: 4) {
                            Image(systemName: call.video ? "video.fill" : "phone.fill")
                            Text(call.detail(at: Date()))
                            Spacer()
                            Text(call.date, style: Calendar.current.isDateInToday(call.date) ? .time : .date)
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(6).contentShape(Rectangle())
            .background(Color.jade.opacity(selected == chat ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
    }

    private func details(_ chat: String) -> some View {
        let history = store.calls.filter { $0.chat == chat }
        return VStack(spacing: 18) {
            Avatar(store: store, jid: chat, size: 84).id(chat)
            Text(store.name(chat)).font(.title2.weight(.semibold)).lineLimit(2)
            HStack(spacing: 16) {
                CallButtons(store: store, chat: chat, expanded: true)
                Button {
                    store.open(chat)
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "message").font(.system(size: 20)).frame(height: 24)
                        Text("Message").font(.callout)
                    }
                }.buttonStyle(.plain)
            }.foregroundStyle(Color.jade)
            Text("Calls and screen sharing open in WhatsApp.").font(.callout).foregroundStyle(.secondary)
            Divider()
            List(history) { call in
                HStack(spacing: 12) {
                    Image(systemName: call.video ? "video" : "phone")
                    VStack(alignment: .leading) {
                        Text(call.title).fontWeight(.medium)
                        Text(call.detail(at: Date())).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(call.date.formatted(.dateTime.hour().minute().day().month(.abbreviated)))
                        .foregroundStyle(.secondary)
                }.padding(.vertical, 4)
            }.listStyle(.inset).scrollContentBackground(.hidden)
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct CallLinks: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Join with a link").font(.headline)
            TextField("https://call.whatsapp.com/…", text: $link)
            if let url = CallDestination.callLink(link) {
                Link("Open call link", destination: url).disabled(store.demo)
            } else if !link.isEmpty {
                Text("Enter a WhatsApp voice or video call link.").foregroundStyle(.secondary)
            }
            Divider()
            Text("Create a link").font(.headline)
            Text("In WhatsApp, choose Calls, then New call link. Copy the link to share in a chat.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Open WhatsApp") {
                dismiss()
                CallDestination.open(store)
            }.disabled(store.demo)
            if store.demo { Text("Calling is unavailable in the demo.").foregroundStyle(.secondary) }
        }.padding().frame(width: 325)
    }
}
