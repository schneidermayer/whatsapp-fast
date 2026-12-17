import QuickLookUI
import SwiftUI

struct Conversation: View {
    @ObservedObject var store: Store
    let chat: String
    @State private var firstVisible = true
    @State private var atBottom = true
    @State private var selection: Set<String>?
    @State private var highlight: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Button {
                    store.panel = .info(chat)
                } label: {
                    HStack {
                        Avatar(store: store, jid: chat, size: 36)
                            .overlay(alignment: .bottomTrailing) {
                                if let seconds = store.timers[chat] {
                                    Image(systemName: "timer").font(.caption.bold()).padding(2)
                                        .background(Color.panel, in: Circle())
                                        .help(
                                            "Disappearing messages · "
                                                + (MessageTimer(rawValue: seconds)?.title ?? "On"))
                                }
                            }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(store.name(chat)).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            if let sender = store.typing[chat] {
                                Text(store.name(sender) + " is typing…").foregroundStyle(Color.jade)
                            } else if let ids = store.contacts[chat]?.members {
                                Text(ids.prefix(10).map(store.name).joined(separator: ", ")).lineLimit(1)
                                    .font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                        }
                    }.contentShape(Rectangle())
                }.accessibilityIdentifier("chatInfo")
                Spacer()
                CallButtons(store: store, chat: chat)
                Button {
                    store.find.toggle()
                } label: {
                    Image(systemName: "magnifyingglass").font(.system(size: 16))
                }
                .help("Find in chat")
            }.padding(.horizontal, 18).frame(height: 56).buttonStyle(.plain)
            if store.find { SearchBar(query: $store.chatQuery, chat: true).padding(.horizontal).padding(.bottom, 9) }
            Divider()
            timeline
            Divider()
            if let selection {
                let items = store.thread.filter { selection.contains($0.id) && $0.canShare }
                HStack {
                    Button("Cancel") { self.selection = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Text("\(items.count) selected")
                    Spacer()
                    Button("Forward…") {
                        store.panel = .forward(items)
                        self.selection = nil
                    }.accessibilityIdentifier("selection.forward").disabled(items.isEmpty)
                }.padding()
            } else if store.contacts[chat]?.members == [] && chat.hasSuffix("@g.us") {
                Text("You are no longer a member of this group.").foregroundStyle(.secondary).padding()
            } else {
                Composer(store: store, chat: chat)
            }
        }
        .background(.bar)
        .onChange(of: store.find) {
            if !store.find && !store.chatQuery.isEmpty {
                store.chatQuery = ""
                store.searchThread()
            }
        }
        .task(id: store.chatQuery) {
            guard store.find else { return }
            if !store.chatQuery.isEmpty { try? await Task.sleep(for: .milliseconds(160)) }
            if !Task.isCancelled { store.searchThread() }
        }
    }

    private var timeline: some View {
        GeometryReader { geo in
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 5) {
                        if store.thread.count >= store.limit {
                            Button("Load earlier messages") {
                                store.limit += 80
                                store.loadThread()
                            }
                            .buttonStyle(.bordered)
                        }
                        ForEach(Array(store.thread.enumerated()), id: \.element.id) { index, m in
                            let previous = index == 0 ? nil : store.thread[index - 1]
                            let day = previous.map { !Calendar.current.isDate($0.date, inSameDayAs: m.date) } ?? true
                            if day {
                                Text(
                                    Calendar.current.isDateInToday(m.date)
                                        ? "Today" : m.date.formatted(date: .abbreviated, time: .omitted)
                                )
                                .font(.caption.weight(.medium)).padding(.vertical, 5).padding(.horizontal, 12)
                                .background(.regularMaterial, in: Capsule()).padding(.vertical, 7)
                            }
                            Bubble(
                                store: store, m: m, groupStart: day || m.sender != previous?.sender,
                                width: geo.size.width * 0.66, selection: $selection
                            )
                            .background(highlight == m.id ? Color.jade.opacity(0.18) : .clear)
                            .id(m.id)
                        }
                        Color.clear.frame(height: 1).id("end")
                            .onAppear { atBottom = true }.onDisappear { atBottom = false }
                    }.padding(.vertical, 10).padding(.horizontal, 16)
                }
                .defaultScrollAnchor(.bottom)
                .overlay(alignment: .bottomTrailing) {
                    if store.hasNewerMessages {
                        Button("Latest messages") {
                            firstVisible = true
                            store.open(chat)
                        }.padding()
                    } else if !atBottom && !store.thread.isEmpty {
                        Button {
                            reader.scrollTo("end", anchor: .bottom)
                        } label: {
                            Image(systemName: "chevron.down").padding(9).background(.regularMaterial, in: Circle())
                        }.buttonStyle(.plain).padding()
                    }
                }
                .onChange(of: store.thread.last?.id, initial: true) {
                    let first = firstVisible
                    if !store.thread.isEmpty { firstVisible = false }
                    if store.jump == nil && (first || atBottom || store.thread.last?.mine == true) {
                        DispatchQueue.main.async { reader.scrollTo("end", anchor: .bottom) }
                    }
                }
                .task(
                    id: store.jump.flatMap { target in
                        store.thread.contains(where: { $0.id == target }) ? target : nil
                    }
                ) {
                    guard let id = store.jump, store.thread.contains(where: { $0.id == id }) else { return }
                    await Task.yield()
                    guard !Task.isCancelled, store.jump == id else { return }
                    reader.scrollTo(id, anchor: .center)
                    highlight = id
                    store.jump = nil
                }
                .task(id: highlight) {
                    guard highlight != nil else { return }
                    try? await Task.sleep(for: .seconds(1.2))
                    if !Task.isCancelled { withAnimation { highlight = nil } }
                }
                .background(Wallpaper())
            }
        }
    }
}

struct Wallpaper: View {
    @Environment(\.colorScheme) var scheme
    private static let tile = NSImage(size: NSSize(width: 256, height: 256), flipped: false) { rect in
        let icons = [
            "leaf", "camera", "sparkles", "cloud", "music.note", "bicycle", "star", "paperplane", "heart",
            "bolt", "cup.and.saucer", "moon.stars", "sun.max", "headphones", "globe", "guitars", "message",
            "lightbulb", "umbrella", "gamecontroller", "balloon", "mountain.2", "face.smiling", "sailboat",
        ]
        for i in 0..<32 {
            guard let icon = NSImage(systemSymbolName: icons[i % icons.count], accessibilityDescription: nil) else {
                continue
            }
            let w = CGFloat(15 + (i * 37) % 13)
            NSGraphicsContext.saveGraphicsState()
            let t = NSAffineTransform()
            t.translateX(by: CGFloat(32 + i % 4 * 64 + (i / 4 % 2) * 18), yBy: CGFloat(16 + i / 4 * 32))
            t.rotate(byDegrees: CGFloat((i * 73) % 85 - 42))
            t.concat()
            icon.draw(
                in: NSRect(x: -w / 2, y: -w / 2, width: w, height: w), from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
        }
        return true
    }
    var body: some View {
        (scheme == .dark ? Color(red: 0.065, green: 0.105, blue: 0.12) : Color(red: 0.946, green: 0.926, blue: 0.89))
            .overlay(
                Image(nsImage: Self.tile).renderingMode(.template).resizable(resizingMode: .tile)
                    .foregroundStyle(Color.primary.opacity(0.055)))
    }
}

struct Bubble: View {
    @ObservedObject var store: Store
    let m: Message
    let groupStart: Bool
    let width: CGFloat
    @Binding var selection: Set<String>?
    @State private var hover = false
    @State private var reacting = false
    @State private var customEmoji = ""
    @State private var deleting = false
    @Environment(\.colorScheme) var scheme
    private var group: Bool { m.chat.hasSuffix("@g.us") && !m.mine }
    private var tint: Color {
        if m.mine {
            return scheme == .dark
                ? Color(red: 0.02, green: 0.34, blue: 0.29) : Color(red: 0.85, green: 0.99, blue: 0.81)
        }
        return scheme == .dark ? Color(red: 0.15, green: 0.19, blue: 0.21) : .white
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            if let selection, m.canShare {
                let checked = selection.contains(m.id)
                Button {
                    if checked { self.selection?.remove(m.id) } else { self.selection?.insert(m.id) }
                } label: {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle").font(.title2)
                }.buttonStyle(.plain).disabled(!checked && selection.count >= Forwarding.maxMessages)
                    .accessibilityIdentifier("select." + m.id)
            }
            if m.mine {
                Spacer(minLength: 0)
                tools
            }
            if group {
                if groupStart {
                    Avatar(store: store, jid: m.sender, size: 29)
                } else {
                    Color.clear.frame(width: 29, height: 1)
                }
            }
            VStack(alignment: m.mine ? .trailing : .leading, spacing: -3) {
                BubbleLayout(maximum: width - 20) { content }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(tint, in: RoundedRectangle(cornerRadius: 10))
                    .shadow(color: .black.opacity(0.09), radius: 0.7, y: 1)

                if let reactions = m.reactions, !reactions.isEmpty {
                    Button {
                        reacting = true
                    } label: {
                        Text(
                            Set(reactions.values).sorted().joined() + (reactions.count > 1 ? " \(reactions.count)" : "")
                        )
                        .padding(.horizontal, 6).padding(.vertical, 2).background(Color.panel, in: Capsule())
                    }.buttonStyle(.plain).padding(.horizontal, 6)
                }
            }
            .contextMenu { actions }
            .onTapGesture(count: 2) { reply() }
            .confirmationDialog("Delete this message for everyone?", isPresented: $deleting) {
                Button("Delete for everyone", role: .destructive) { perform("delete") }
            }
            if !m.mine {
                tools
                Spacer(minLength: 0)
            }
        }.padding(.top, groupStart ? 4 : 0).contentShape(Rectangle()).onHover { hover = $0 }
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 4) {
            if group && groupStart {
                Text(store.name(m.sender)).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(scheme == .dark ? Color.mint : Color(red: 0, green: 0.45, blue: 0.37))
            }
            if m.forwarded == true {
                Label(
                    (m.forwardingScore ?? 0) >= 5 ? "Forwarded many times" : "Forwarded",
                    systemImage: "arrowshape.turn.up.right"
                ).italic().foregroundStyle(.secondary)
            }
            if let quote = m.quote {
                Button {
                    if store.thread.contains(where: { $0.id == quote }) {
                        store.jump = quote
                    } else {
                        store.locate(m.chat, id: quote)
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.name(m.quoteName ?? "Reply")).bold().foregroundStyle(
                                scheme == .dark ? Color.mint : Color.jade)
                            Text(m.quoteText ?? "Message").lineLimit(2)
                        }
                        if let original = store.thread.first(where: { $0.id == quote }), original.media {
                            Thumbnail(message: original, size: 40)
                        }
                    }.padding(7).background(Color.primary.opacity(0.06)).overlay(alignment: .leading) {
                        Color.jade.frame(width: 3)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain).accessibilityIdentifier("quote." + quote)
            }
            if let card = m.card {
                if let url = card.url, ["http", "https"].contains(url.scheme) {
                    Link(destination: url) {
                        VStack(alignment: .leading, spacing: 3) {
                            Label(card.title, systemImage: m.kind == "location" ? "mappin.circle" : "link")
                                .font(.headline).lineLimit(2)
                            if let detail = card.detail { Text(detail).font(.caption).lineLimit(1) }
                        }.padding(9).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                    }.buttonStyle(.plain)
                } else if let phone = card.phone, let id = RecipientView.phoneID(phone) {
                    Button(card.title, systemImage: "message") { store.open(id) }
                }
            }
            if m.media { MediaView(store: store, message: m) }
            if let poll = m.poll { PollView(store: store, message: m, poll: poll) }
            StampedText {
                bodyText
                stamp
            }
        }
    }

    @ViewBuilder private var bodyText: some View {
        if m.kind == "delete" {
            Text(m.preview).italic().foregroundStyle(.secondary)
        } else if m.poll == nil && !m.text.isEmpty {
            Text(displayText).accessibilityIdentifier("message." + m.id).font(.system(size: 14)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var displayText: AttributedString {
        var text = MessageFormatting.render(m.text)
        for id in m.mentions ?? [] {
            let number = id.prefix(while: { $0 != "@" })
            if let range = text.range(of: "@" + number) {
                var mention = AttributedString("@" + store.name(m.mentionAliases?[id] ?? id))
                mention.foregroundColor = .jade
                text.replaceSubrange(range, with: mention)
            }
        }
        return MessageLinks.add(to: text)
    }

    private var stamp: some View {
        HStack(spacing: 3) {
            if m.starred == true { Image(systemName: "star.fill") }
            if m.edited == true { Text("edited") }
            if let t = m.expires, t > 0 {
                Image(systemName: "timer").help("Disappears " + Date(timeIntervalSince1970: Double(t)).formatted())
            }
            Text(m.date, style: .time)
            if m.mine {
                Text(m.receipt == nil ? "✓" : "✓✓").kerning(-2).padding(.trailing, 2)
                    .foregroundStyle(m.receipt == "read" ? Color.cyan : .secondary)
            }
        }.font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
    }

    private var tools: some View {
        HStack(spacing: 4) {
            if m.canShare {
                Button {
                    reply()
                } label: {
                    Image(systemName: "arrowshape.turn.up.left")
                }
                .buttonStyle(.plain).help("Reply").accessibilityIdentifier("reply." + m.id)
                Button {
                    store.panel = .forward([m])
                } label: {
                    Image(systemName: "arrowshape.turn.up.right")
                }
                .buttonStyle(.plain).help("Forward").accessibilityIdentifier("forward." + m.id)
            }
            Button {
                reacting = true
            } label: {
                Image(systemName: "face.smiling")
            }.buttonStyle(.plain)
                .popover(isPresented: $reacting) {
                    VStack {
                        HStack {
                            ForEach(["👍", "❤️", "😂", "😮", "😢", "🙏", "🔥"], id: \.self) { emoji in
                                Button(emoji) { react(emoji) }.buttonStyle(.plain).font(.title)
                            }
                        }
                        HStack {
                            TextField("Other emoji", text: $customEmoji).frame(width: 110)
                                .onSubmit { if customEmoji.count == 1 { react(customEmoji) } }
                            Button("React") { react(customEmoji) }.disabled(customEmoji.count != 1)
                        }
                        if let reactions = m.reactions {
                            ForEach(reactions.keys.sorted(), id: \.self) { key in
                                Text((key == "me" ? "You" : store.name(key)) + "  " + (reactions[key] ?? ""))
                            }
                        }
                    }.padding(10)
                }
            Menu {
                actions
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }.padding(6).background(.regularMaterial, in: Capsule())
            .opacity((hover || reacting) && selection == nil && m.kind != "delete" ? 1 : 0)
            .allowsHitTesting((hover || reacting) && selection == nil && m.kind != "delete")
    }

    @ViewBuilder private var actions: some View {
        if m.kind != "delete" {
            if m.canShare {
                Button("Reply") { reply() }
                Button("Forward…") { store.panel = .forward([m]) }
                Button("Select messages…") { selection = [m.id] }
            }
            Button("React…") { reacting = true }
            if !m.text.isEmpty {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(m.text, forType: .string)
                }
            }
            Button(m.starred == true ? "Unstar" : "Star") { store.star(m) }
            if m.mine {
                if m.kind == "text" {
                    Button("Edit") {
                        store.quote = nil
                        store.edit = m
                    }
                }
                Button("Delete for everyone…", role: .destructive) { deleting = true }
            }
        }
    }
    private func reply() {
        guard m.canShare, selection == nil else { return }
        store.edit = nil
        store.quote = m
    }
    private func react(_ emoji: String) {
        reacting = false
        customEmoji = ""
        perform("react", text: m.reactions?["me"] == emoji ? "" : emoji)
    }
    private func perform(_ type: String, text: String? = nil) {
        store.send(Request(type: type, chat: m.chat, text: text, message: m))
    }
}

// Propose a finite width before measuring height, including inside lazy rows.
private struct BubbleLayout: Layout {
    let maximum: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        return content.sizeThatFits(.init(width: maximum, height: nil))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(width: maximum, height: nil))
    }
}

private struct StampedText: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let stamp = subviews.last?.sizeThatFits(.unspecified) else { return .zero }
        guard subviews.count == 2 else { return stamp }
        let text = subviews[0].sizeThatFits(.init(width: proposal.width, height: nil))
        let inline = text.width + 12 + stamp.width
        if inline <= (proposal.width ?? .infinity) {
            return CGSize(width: inline, height: max(text.height, stamp.height))
        }
        return CGSize(width: max(text.width, stamp.width), height: text.height + stamp.height + 2)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        if subviews.count == 2 {
            subviews[0].place(at: bounds.origin, proposal: .init(width: proposal.width, height: nil))
        }
        subviews.last?.place(
            at: CGPoint(x: bounds.maxX, y: bounds.maxY), anchor: .bottomTrailing, proposal: .unspecified)
    }
}

enum MessageLinks {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    static func add(to source: AttributedString) -> AttributedString {
        let plain = String(source.characters)
        guard plain.contains(".") else { return source }
        var result = source
        for match in detector?.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) ?? [] {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                let range = Range(match.range, in: plain),
                let start = AttributedString.Index(range.lowerBound, within: result),
                let end = AttributedString.Index(range.upperBound, within: result)
            else { continue }
            result[start..<end].link = url
            result[start..<end].underlineStyle = .single
        }
        return result
    }
}
