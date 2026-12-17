import CoreImage.CIFilterBuiltins
import SwiftUI

extension Color {
    static let jade = Color(red: 0.01, green: 0.62, blue: 0.42)
    static let panel = Color(nsColor: .controlBackgroundColor)
}

struct Avatar: View {
    @ObservedObject var store: Store
    let jid: String
    var size: CGFloat = 40
    var body: some View {
        let initials = store.name(jid).split(separator: " ").prefix(2).compactMap(\.first)
        let hue = Double(jid.utf8.reduce(0) { ($0 * 31 + Int($1)) % 360 }) / 360
        ZStack {
            Circle().fill(Color(hue: hue, saturation: 0.52, brightness: 0.82).gradient)
            if let url = store.avatarURLs[jid] {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    ProgressView().controlSize(.small)
                }
            } else if jid.hasSuffix("@g.us") {
                Image(systemName: "person.2.fill").font(.system(size: size * 0.43))
            } else {
                Text(String(initials).uppercased()).font(.system(size: size * 0.37, weight: .medium))
            }
        }
        .foregroundStyle(.white).frame(width: size, height: size).clipShape(Circle())
        .task(id: store.online) { store.avatar(jid) }
    }
}

struct RootView: View {
    @ObservedObject var store: Store
    var body: some View {
        VStack(spacing: 0) {
            if !store.online && store.user.isEmpty && !store.demo {
                PairView(store: store)
            } else {
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        Sidebar(store: store, wide: geo.size.width >= 1060)
                        Divider()
                        VStack(spacing: 0) {
                            IncomingCallBanner(store: store)
                            if !store.online {
                                HStack {
                                    Text(store.pairingText.isEmpty ? "Connecting…" : store.pairingText)
                                    Button("Reconnect") { store.reconnect() }
                                }.padding(8)
                            }
                            switch store.section {
                            case .calls: CallsView(store: store)
                            case .updates: UpdatesView(store: store)
                            default:
                                HStack(spacing: 0) {
                                    ChatList(store: store).frame(width: min(378, max(280, geo.size.width * 0.295)))
                                    Divider()
                                    if let chat = store.selected {
                                        Conversation(store: store, chat: chat).id(chat)
                                    } else {
                                        WelcomeView()
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if let error = store.error {
                HStack {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error).lineLimit(3)
                    Spacer()
                    Button("Dismiss") { store.error = nil }
                }.padding(10).background(.bar)
            }
            ForEach(Array(store.failed.values), id: \.request) { r in
                HStack {
                    Text("Failed to \(r.type) · \(store.name(r.chat ?? ""))").lineLimit(1)
                    Text(r.text ?? "").lineLimit(1).foregroundStyle(.secondary)
                    Spacer()
                    Button("Retry") {
                        store.failed[r.request] = nil
                        store.send(r)
                    }.disabled(!store.online)
                    Button("Discard") { store.failed[r.request] = nil }
                }.padding(8)
            }
            if !store.pending.isEmpty { ProgressView().progressViewStyle(.linear).controlSize(.small) }
        }
        .frame(minWidth: 840, minHeight: 550).tint(.jade)
        .onChange(of: store.section) { store.sectionChanged() }
        .sheet(item: $store.panel) { panel in
            switch panel {
            case .settings: PreferencesView(store: store)
            case .info(let chat): InfoView(store: store, chat: chat)
            case .poll(let chat): NewPollView(store: store, chat: chat)
            case .status: NewStatusView(store: store)
            default: RecipientView(store: store, panel: panel)
            }
        }
    }
}

private struct WelcomeView: View {
    @Environment(\.colorScheme) var scheme
    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: "phone.bubble").font(.system(size: 50, weight: .medium)).padding(.bottom, 10)
            Text("whatsapp-fast").font(.system(size: 34, weight: .bold))
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            Text("Version " + (version ?? "development")).font(.caption)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            Label("Select a chat or press ⌘N to start one", systemImage: "square.and.pencil")
                .font(.callout).padding(.bottom, 30)
        }
        .foregroundStyle(.secondary)
        .background(scheme == .dark ? Color(white: 0.045) : Color(white: 0.97))
    }
}

struct Sidebar: View {
    @ObservedObject var store: Store
    let wide: Bool
    @State private var more = true
    var body: some View {
        VStack(spacing: 0) {
            ForEach(SectionID.allCases, id: \.self) { item in
                if item == .archived {
                    if wide {
                        Button {
                            more.toggle()
                        } label: {
                            HStack {
                                Text("More").font(.caption.bold())
                                Spacer()
                                Image(systemName: more ? "chevron.down" : "chevron.right").font(.caption)
                            }.foregroundStyle(.secondary).padding(.horizontal, 10).frame(height: 32)
                                .contentShape(Rectangle())
                        }.padding(.top, 10)
                    } else {
                        Divider().padding(.vertical, 8)
                    }
                }
                if !wide || more || (item != .archived && item != .starred) {
                    tab(item)
                }
            }
            Spacer()
            if store.demo { Text("Demo").font(.caption).foregroundStyle(.secondary) }
            Button {
                store.panel = .settings
            } label: {
                HStack {
                    Avatar(store: store, jid: store.user, size: 28)
                    if wide {
                        Text("Settings")
                        Spacer()
                        Image(systemName: "gearshape")
                    }
                }.frame(height: 40).contentShape(Rectangle()).padding(.horizontal, 8)
            }.accessibilityIdentifier("settings").help("Settings")
        }
        .buttonStyle(.plain).padding(.horizontal, 10).padding(.top, 41).padding(.bottom, 5)
        .frame(width: wide ? 226 : 78).background(.regularMaterial)
        .onChange(of: store.section) { if [.archived, .starred].contains(store.section) { more = true } }
    }

    private func tab(_ item: SectionID) -> some View {
        Button {
            if item == .media {
                store.browseMedia()
            } else {
                store.section = item
                store.query = ""
                store.search()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: item.icon).font(.system(size: 17)).frame(width: 24)
                if wide {
                    Text(item.rawValue)
                    Spacer()
                    if item == .chats && store.unread > 0 { Text("\(store.unread)") }
                    if item == .archived {
                        let count = store.chats.lazy.filter {
                            store.prefs.archived.contains($0.id) && store.hasUnread($0.id)
                        }.count
                        if count > 0 { Text("\(count)") }
                    }
                }
            }
            .foregroundStyle(store.section == item ? Color.primary : .secondary)
            .frame(maxWidth: .infinity).frame(height: 32).padding(.horizontal, 10)
            .background(
                store.section == item ? Color.primary.opacity(0.09) : .clear,
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(Rectangle())
        }.accessibilityIdentifier("tab." + item.rawValue).help(item.rawValue)
    }
}

struct PairView: View {
    @ObservedObject var store: Store
    var body: some View {
        HStack(spacing: 55) {
            VStack(alignment: .leading, spacing: 20) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                Text("Link your phone").font(.largeTitle.bold())
                Text("1.  Open WhatsApp on your phone.")
                Text("2.  Go to Settings or Menu → Linked devices.")
                Text("3.  Tap Link a device and scan this code.")
                Text("This unofficial client saves chats and keys on this Mac.").font(.callout).foregroundStyle(
                    .secondary)
            }
            VStack {
                if store.state == "qr", let image = code {
                    Image(nsImage: image).interpolation(.none).resizable().frame(width: 264, height: 264)
                        .padding(14).background(.white, in: RoundedRectangle(cornerRadius: 12))
                } else if store.state == "connecting" {
                    ProgressView("Connecting to WhatsApp…")
                } else {
                    Text(store.pairingText).multilineTextAlignment(.center)
                    Button("Link device") { store.reconnect() }.buttonStyle(.borderedProminent)
                }
            }.frame(width: 295)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(.regularMaterial)
    }

    private var code: NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(store.pairingText.utf8)
        filter.correctionLevel = "L"
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
            let cg = CIContext().createCGImage(image, from: image.extent)
        else { return nil }
        return NSImage(cgImage: cg, size: .zero)
    }
}

struct ChatList: View {
    @ObservedObject var store: Store
    @State private var unread = false
    @State private var groupsOnly = false
    var body: some View {
        let chats = rows
        VStack(spacing: 0) {
            header
            SearchBar(query: $store.query).padding(.horizontal, 16).padding(.bottom, 10)
            if store.section == .media {
                HStack {
                    if let chat = store.mediaChat {
                        Button {
                            store.browseMedia()
                        } label: {
                            Label(store.name(chat), systemImage: "xmark.circle.fill").lineLimit(1)
                        }.help("Show all chats")
                    }
                    Spacer()
                    Picker("Show", selection: $store.mediaFilter) {
                        ForEach(MediaFilter.allCases, id: \.self) { Text($0.rawValue) }
                    }.labelsHidden().fixedSize().accessibilityIdentifier("media.filter")
                        .onChange(of: store.mediaFilter) { store.search() }
                }.padding(.horizontal, 16).padding(.bottom, 8)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    if store.section == .communities {
                        communities
                    } else {
                        ForEach(chats) { row in
                            rowView(row.message, count: row.unread)
                                .contextMenu { ChatActions(store: store, id: row.id) }
                        }
                    }
                    if !store.results.isEmpty {
                        if !chats.isEmpty {
                            Text("Messages").font(.headline).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding()
                        }
                        ForEach(store.results, id: \.key) { m in rowView(m, count: 0, match: true) }
                        if store.results.count == store.searchLimit {
                            Button("Show more") { store.search(more: true) }.padding()
                        }
                    } else if chats.isEmpty && store.section != .communities {
                        Text(store.query.isEmpty && store.section == .archived ? "No archived chats" : "No results")
                            .foregroundStyle(.secondary).padding()
                    }
                }.padding(.horizontal, 9)
            }.id(store.section)
        }.background(Color.panel)
            .task(id: store.query) {
                if !store.query.isEmpty { try? await Task.sleep(for: .milliseconds(180)) }
                if !Task.isCancelled { store.search() }
            }
            .onChange(of: store.section) {
                unread = false
                groupsOnly = false
            }
    }

    private var header: some View {
        HStack {
            Menu {
                Button("New chat…") { store.panel = .newChat }
                Button("New group…") { store.panel = .group }
                if [.chats, .archived].contains(store.section) {
                    Divider()
                    Toggle("Unread only", isOn: $unread)
                    Toggle("Groups only", isOn: $groupsOnly)
                }
                if let chat = store.selected {
                    Divider()
                    Button("New poll…") { store.panel = .poll(chat) }
                        .disabled(!store.online || store.contacts[chat]?.members == [])
                    ChatActions(store: store, id: chat)
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 16, weight: .bold))
                    .frame(width: 36, height: 36).background(Color.primary.opacity(0.09), in: Circle())
            }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
                .accessibilityIdentifier("chat.menu")
            Spacer()
            Button {
                unread = false
                groupsOnly = false
            } label: {
                Text(
                    unread && groupsOnly
                        ? "Unread groups" : unread ? "Unread" : groupsOnly ? "Groups" : store.section.rawValue
                )
                .font(.system(size: 14, weight: .bold))
            }.foregroundStyle(.primary)
            Spacer()
            Button {
                store.panel = .newChat
            } label: {
                Image(systemName: "plus").font(.system(size: 18, weight: .medium))
                    .frame(width: 36, height: 36).background(Color.primary.opacity(0.12), in: Circle())
            }.accessibilityIdentifier("newChat").help("New chat")
        }.buttonStyle(.plain).padding(.horizontal, 11).frame(height: 56)
    }

    @ViewBuilder private var communities: some View {
        let groups = Dictionary(
            grouping: store.contacts.values.filter {
                $0.community != nil && $0.community != $0.id && $0.members != []
                    && (store.query.isEmpty || $0.name.localizedCaseInsensitiveContains(store.query)
                        || store.name($0.community ?? "").localizedCaseInsensitiveContains(store.query))
            }, by: { $0.community ?? "" })
        if groups.isEmpty { Text("No linked groups").foregroundStyle(.secondary).padding() }
        ForEach(groups.keys.sorted(), id: \.self) { id in
            Text(store.name(id)).font(.headline).frame(maxWidth: .infinity, alignment: .leading).padding()
            ForEach((groups[id] ?? []).sorted { $0.name < $1.name }) { group in
                Button {
                    store.open(group.id)
                } label: {
                    HStack {
                        Avatar(store: store, jid: group.id)
                        Text(group.name).lineLimit(1)
                        Spacer()
                    }.padding(9).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("community." + group.id)
            }
        }
    }

    private var rows: [Summary] {
        guard store.section == .chats || store.section == .archived else { return [] }
        return store.chats.filter { row in
            let archived = store.prefs.archived.contains(row.id)
            return (archived == (store.section == .archived) || (store.section == .chats && !store.query.isEmpty))
                && (!groupsOnly || row.id.hasSuffix("@g.us")) && (!unread || store.hasUnread(row.id))
                && (store.query.isEmpty || store.name(row.id).localizedCaseInsensitiveContains(store.query)
                    || CallDestination.phone(row.id)?.contains(store.query) == true)
        }
    }

    private func rowView(_ m: Message, count: Int, match: Bool = false) -> some View {
        let selected = store.selected == m.chat && !match
        return Button {
            store.open(m.chat, at: match ? m : nil)
        } label: {
            HStack(spacing: 10) {
                if match && m.media {
                    Thumbnail(message: m, size: 48)
                } else {
                    Avatar(store: store, jid: m.chat, size: 48)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(store.name(m.chat)).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(
                            m.date,
                            format: Calendar.current.isDateInToday(m.date)
                                ? .dateTime.hour().minute() : .dateTime.day().month()
                        )
                        .font(.system(size: 12)).foregroundStyle(count > 0 ? Color.jade : .secondary)
                    }
                    HStack {
                        if !match && store.typing[m.chat] != nil {
                            Text("typing…").foregroundStyle(Color.jade)
                        } else if !match, let draft = store.drafts[m.chat], store.selected != m.chat {
                            (Text("Draft: ").foregroundColor(.jade) + Text(draft)).lineLimit(1)
                        } else {
                            let prefix =
                                m.mine ? "You: " : (m.chat.hasSuffix("@g.us") ? store.name(m.sender) + ": " : "")
                            Text(prefix + m.preview).lineLimit(1).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if store.section == .chats && store.prefs.archived.contains(m.chat) {
                            Image(systemName: "archivebox").foregroundStyle(.secondary)
                        }
                        if store.prefs.muted.contains(m.chat) {
                            Image(systemName: "bell.slash.fill").foregroundStyle(.secondary)
                        }
                        if store.prefs.pinned.contains(m.chat) {
                            Image(systemName: "pin.fill").foregroundStyle(.secondary)
                        }
                        if !match && count == 0 && store.prefs.markedUnread?.contains(m.chat) == true {
                            Circle().fill(Color.jade).frame(width: 11, height: 11).accessibilityLabel("Unread")
                        } else if count > 0 {
                            Text("\(count)").font(.caption.bold()).foregroundStyle(.white).padding(.horizontal, 5)
                                .frame(minWidth: 18, minHeight: 18).background(Color.jade, in: Capsule())
                        }
                    }
                }.frame(height: 69).overlay(alignment: .bottom) { if !selected { Divider() } }
            }.padding(.horizontal, 10).contentShape(Rectangle())
                .background(selected ? Color.primary.opacity(0.095) : .clear, in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain).accessibilityIdentifier("row." + m.chat)
    }
}

struct SearchBar: View {
    @Binding var query: String
    var chat = false
    @FocusState private var focused: Bool
    var body: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search", text: $query).textFieldStyle(.plain)
                .accessibilityIdentifier(chat ? "findInChat" : "search").focused($focused)
                .onAppear { if chat { focused = true } }
                .onReceive(NotificationCenter.default.publisher(for: .searchChats)) { _ in
                    if !chat { focused = true }
                }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }.buttonStyle(.plain)
            }
        }.padding(.horizontal, 13).frame(height: 36).background(Color.primary.opacity(0.065), in: Capsule())
    }
}
