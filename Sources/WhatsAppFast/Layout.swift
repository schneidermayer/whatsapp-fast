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
                                    ChatList(store: store).frame(width: min(365, max(280, geo.size.width * 0.285)))
                                    Divider()
                                    if let chat = store.selected {
                                        Conversation(store: store, chat: chat).id(chat)
                                    } else {
                                        ContentUnavailableView(
                                            "wahtsapp-fast", systemImage: "bubble.left.and.bubble.right",
                                            description: Text("Select a chat or press ⌘N to start one."))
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
            case .status: NewStatusView(store: store)
            default: RecipientView(store: store, panel: panel)
            }
        }
    }
}

struct Sidebar: View {
    @ObservedObject var store: Store
    let wide: Bool
    var body: some View {
        content(wide).frame(width: wide ? 203 : 78).background(.regularMaterial)
    }

    private func content(_ wide: Bool) -> some View {
        VStack(spacing: 3) {
            ForEach(SectionID.allCases, id: \.self) { item in
                if item == .media { Divider().padding(.vertical, 8) }
                Button {
                    store.section = item
                    store.query = ""
                    store.search()
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.icon).font(.system(size: 16))
                            .frame(width: 26).foregroundStyle(Color.jade)
                        if wide {
                            Text(item.rawValue)
                            Spacer()
                            if item == .chats && store.unread > 0 {
                                Text("\(store.unread)").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity).frame(height: 32).padding(.horizontal, 8)
                    .background(
                        store.section == item ? Color.primary.opacity(0.09) : .clear,
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .contentShape(Rectangle())
                }.accessibilityIdentifier("tab." + item.rawValue).help(item.rawValue)
            }
            Spacer()
            if store.demo { Text("Demo").font(.caption).foregroundStyle(.secondary) }
            Divider()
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
        .buttonStyle(.plain).padding(.horizontal, 10).padding(.top, 49).padding(.bottom, 5)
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
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Text(store.section.rawValue).font(.system(size: 22, weight: .bold))
                Spacer()
                Button {
                    unread.toggle()
                } label: {
                    Image(
                        systemName: unread
                            ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }.help("Unread only")
                Button {
                    store.panel = .newChat
                } label: {
                    Image(systemName: "square.and.pencil")
                }.accessibilityIdentifier("newChat").help("New chat")
            }.font(.system(size: 17)).buttonStyle(.plain).padding(.horizontal, 18).frame(height: 56)
            SearchBar(query: $store.query).padding(.horizontal, 14).padding(.bottom, 12)
            ScrollView {
                LazyVStack(spacing: 0) {
                    if store.section != .media && store.section != .starred {
                        ForEach(rows) { row in
                            rowView(row.message, count: row.unread)
                                .contextMenu { ChatActions(store: store, id: row.id) }
                        }
                    }
                    if !store.results.isEmpty {
                        Text("Messages").font(.headline).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                        ForEach(store.results, id: \.key) { m in rowView(m, count: 0, match: true) }
                    } else if rows.isEmpty || [.media, .starred].contains(store.section) {
                        Text("No results").foregroundStyle(.secondary).padding()
                    }
                }.padding(.horizontal, 9)
            }
        }.background(Color.panel)
            .task(id: store.query) {
                if !store.query.isEmpty { try? await Task.sleep(for: .milliseconds(180)) }
                if !Task.isCancelled { store.search() }
            }
    }

    private var rows: [Summary] {
        store.chats.filter { row in
            let visible =
                store.section == .groups
                ? row.id.hasSuffix("@g.us") : (store.prefs.archived.contains(row.id) == (store.section == .archived))
            return visible && (!unread || row.unread > 0)
                && (store.query.isEmpty || store.name(row.id).localizedCaseInsensitiveContains(store.query))
        }
    }

    private func rowView(_ m: Message, count: Int, match: Bool = false) -> some View {
        let selected = store.selected == m.chat && !match
        return Button {
            store.open(m.chat, at: match ? m : nil)
        } label: {
            HStack(spacing: 10) {
                Avatar(store: store, jid: m.chat, size: 48)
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
                        if store.typing[m.chat] != nil {
                            Text("typing…").foregroundStyle(Color.jade)
                        } else {
                            let prefix =
                                m.mine ? "You: " : (m.chat.hasSuffix("@g.us") ? store.name(m.sender) + ": " : "")
                            Text(prefix + m.preview).lineLimit(1).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if store.prefs.muted.contains(m.chat) {
                            Image(systemName: "bell.slash.fill").foregroundStyle(.secondary)
                        }
                        if store.prefs.pinned.contains(m.chat) {
                            Image(systemName: "pin.fill").foregroundStyle(.secondary)
                        }
                        if count > 0 {
                            Text("\(count)").font(.caption.bold()).foregroundStyle(.white).padding(.horizontal, 5)
                                .frame(minWidth: 18, minHeight: 18).background(Color.jade, in: Capsule())
                        }
                    }
                }.frame(height: 69).overlay(alignment: .bottom) { if !selected { Divider() } }
            }.padding(.horizontal, 10).contentShape(Rectangle())
                .background(selected ? Color.jade.opacity(0.17) : .clear, in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain).accessibilityIdentifier("row." + m.chat)
    }
}

struct SearchBar: View {
    @Binding var query: String
    var body: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search", text: $query).textFieldStyle(.plain).accessibilityIdentifier("search")
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }.buttonStyle(.plain)
            }
        }.padding(.horizontal, 9).frame(height: 30).background(Color.primary.opacity(0.065), in: Capsule())
    }
}
