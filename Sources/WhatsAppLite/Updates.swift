import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct StatusFeed {
    struct Author: Identifiable {
        let id: String
        let stories: [Message]
    }

    let authors: [Author]
    let stories: [Message]
    let nextExpiry: Int?

    init(_ messages: [Message], at time: Int) {
        let valid = messages.filter { Self.isCurrent($0, at: time) }
        nextExpiry = valid.lazy.map { min($0.expires ?? .max, $0.time + 86400) }.min()
        let groups = Dictionary(grouping: valid, by: \.sender)
        authors = groups.map { sender, items in
            // Database rows arrive newest first. Play each person's stories in order.
            Author(id: sender, stories: items.reversed().sorted { $0.time < $1.time })
        }.sorted { lhs, rhs in
            let a = lhs.stories.last!
            let b = rhs.stories.last!
            if a.mine != b.mine { return a.mine }
            return a.time == b.time ? lhs.id < rhs.id : a.time > b.time
        }
        stories = authors.flatMap(\.stories)
    }

    static func isCurrent(_ m: Message, at time: Int) -> Bool {
        guard m.chat == statusID, !m.sender.isEmpty, m.time > time - 86400, m.time <= time + 300,
            (m.expires ?? .max) > time
        else { return false }
        return !["edit", "reaction", "delete"].contains(m.kind)
    }

    static func reply(to m: Message, text: String, at time: Int) -> Request? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isCurrent(m, at: time), !m.mine, m.kind != "unsupported", !body.isEmpty,
            m.sender.hasSuffix("@s.whatsapp.net") || m.sender.hasSuffix("@lid")
        else { return nil }
        return Request(type: "send", chat: m.sender, text: body, message: m)
    }

    static func post(text: String, file: URL?) -> Request? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var kind = "text"
        if let file {
            guard file.isFileURL, let type = UTType(filenameExtension: file.pathExtension) else { return nil }
            if type.conforms(to: .image) {
                kind = "image"
            } else if type.conforms(to: .movie) {
                kind = "video"
            } else {
                return nil
            }
        } else if body.isEmpty {
            return nil
        }
        return Request(type: "send", chat: statusID, text: body, path: file?.path, kind: kind)
    }
}

struct UpdatesView: View {
    @ObservedObject var store: Store
    @State private var selected: String?
    @State private var viewed = Set<String>()
    @State private var feed = StatusFeed([], at: now)

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Updates").font(.title.bold())
                    Spacer()
                    Button {
                        store.panel = .status
                    } label: {
                        Image(systemName: "plus.circle").font(.title3)
                    }.buttonStyle(.plain).help("Add status").accessibilityIdentifier("status.new")
                }.padding(.horizontal).padding(.top, 14)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if feed.authors.first?.stories.first?.mine != true {
                            Button {
                                store.panel = .status
                            } label: {
                                HStack(spacing: 12) {
                                    Avatar(store: store, jid: store.user, size: 48)
                                        .overlay(alignment: .bottomTrailing) {
                                            Image(systemName: "plus.circle.fill").font(.title3)
                                                .foregroundStyle(Color.jade).background(.white, in: Circle())
                                        }
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("My status").fontWeight(.semibold)
                                        Text("Add a status update").foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }.padding(10).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                        ForEach(feed.authors) { author in
                            if let latest = author.stories.last {
                                authorRow(author, latest)
                            }
                        }
                    }.padding(.horizontal, 8)
                }
            }.frame(width: 320).background(Color.panel)
            Divider()
            if let index = feed.stories.firstIndex(where: { $0.id == selected }) {
                let story = feed.stories[index]
                StatusViewer(store: store, message: story, index: index, total: feed.stories.count) { offset in
                    let next = index + offset
                    if feed.stories.indices.contains(next) { selected = feed.stories[next].id }
                }
                .id(story.id)
                .onAppear { viewed.insert(story.id) }
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "circle.dashed").font(.system(size: 44, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("Status").font(.title2.weight(.medium))
                    Text("Share text, photos and videos for 24 hours.").foregroundStyle(.secondary)
                    Button("Add status") { store.panel = .status }.buttonStyle(.borderedProminent).tint(.jade)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: store.statuses, initial: true) { feed = StatusFeed(store.statuses, at: now) }
        .task(id: feed.nextExpiry) {
            guard let deadline = feed.nextExpiry else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, deadline - now)))
                feed = StatusFeed(store.statuses, at: now)
            } catch { /* The next expiration changed. */  }
        }
    }

    private func authorRow(_ author: StatusFeed.Author, _ latest: Message) -> some View {
        let unseen = author.stories.first { !viewed.contains($0.id) }
        let active = author.stories.contains { $0.id == selected }
        return Button {
            selected = (unseen ?? author.stories.first)?.id
        } label: {
            HStack(spacing: 12) {
                Avatar(store: store, jid: author.id, size: 48)
                    .overlay { Circle().stroke(unseen == nil ? Color.secondary : Color.jade, lineWidth: 2).padding(-3) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(latest.mine ? "My status" : store.name(author.id))
                        .fontWeight(.semibold).lineLimit(1)
                    Text(latest.date.formatted(.dateTime.hour().minute().day().month(.abbreviated)))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(String(author.stories.count)).font(.caption).foregroundStyle(.secondary)
            }
            .padding(10).contentShape(Rectangle())
            .background(Color.jade.opacity(active ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain).accessibilityIdentifier("status.author." + author.id)
    }
}

private struct StatusViewer: View {
    @ObservedObject var store: Store
    let message: Message
    let index: Int
    let total: Int
    let move: (Int) -> Void
    @State private var reply = ""
    @State private var deleting = false

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Avatar(store: store, jid: message.sender, size: 34)
                VStack(alignment: .leading) {
                    Text(message.mine ? "My status" : store.name(message.sender)).fontWeight(.semibold).lineLimit(1)
                    Text(message.date.formatted(.dateTime.hour().minute().day().month(.abbreviated)))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if message.mine {
                    Button {
                        deleting = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain).help("Delete status")
                    .disabled(!store.online)
                    .confirmationDialog("Delete this status update?", isPresented: $deleting, titleVisibility: .visible)
                    {
                        Button("Delete", role: .destructive) {
                            guard StatusFeed.isCurrent(message, at: now), message.mine else { return }
                            store.send(Request(type: "delete", chat: statusID, message: message))
                        }
                    }
                }
                Button {
                    move(-1)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(index == 0).help("Previous status")
                Text("\(index + 1) / \(total)").monospacedDigit()
                Button {
                    move(1)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(index + 1 >= total).help("Next status")
            }
            GeometryReader { area in
                ScrollView {
                    VStack(spacing: 12) {
                        if message.kind == "video", let path = message.path,
                            FileManager.default.fileExists(atPath: path)
                        {
                            StatusVideo(url: URL(fileURLWithPath: path))
                                .frame(height: max(180, area.size.height - (message.text.isEmpty ? 0 : 68)))
                        } else if message.media {
                            MediaView(store: store, message: message)
                        }
                        if !message.text.isEmpty {
                            Text(message.text).textSelection(.enabled).multilineTextAlignment(.center)
                                .font(message.media ? .body : .title2.weight(.medium))
                                .foregroundStyle(message.media ? Color.primary : Color.white)
                                .padding()
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: area.size.height)
                }.scrollBounceBehavior(.basedOnSize)
            }
            .background(
                message.media ? Color.secondary.opacity(0.06) : Color(red: 0, green: 0.52, blue: 0.416),
                in: RoundedRectangle(cornerRadius: 12))
            if !message.mine && message.kind != "unsupported" {
                HStack {
                    TextField("Reply privately", text: $reply, axis: .vertical)
                        .lineLimit(1...5).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("status.reply")
                        .messageReturn { send(reply) }
                    Button {
                        send("❤️")
                    } label: {
                        Image(systemName: "heart")
                    }
                    .help("Send a private heart reply")
                    Button {
                        send(reply)
                    } label: {
                        Image(systemName: "paperplane.fill")
                    }
                    .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Send private reply")
                }.disabled(!store.online)
            }
        }.padding(18)
    }

    private func send(_ text: String) {
        guard store.online, let request = StatusFeed.reply(to: message, text: text, at: now) else { return }
        store.send(request)
        store.open(message.sender)
    }
}

private struct StatusVideo: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.player = AVPlayer(url: url)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

struct NewStatusView: View {
    @ObservedObject var store: Store
    @State private var text = ""
    @State private var file: URL?
    @State private var picking = false
    @State private var confirming = false
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("New status").font(.title2.bold())
            if let file, let post = StatusFeed.post(text: text, file: file) {
                let preview = Message(
                    id: file.path, chat: statusID, sender: store.user, mine: true,
                    kind: post.kind ?? "image", filename: file.lastPathComponent, path: file.path)
                MediaView(store: store, message: preview).id(file).frame(maxWidth: .infinity, maxHeight: 220)
                HStack {
                    Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Remove") { self.file = nil }
                }
            }
            TextField(file == nil ? "Write a status" : "Add a caption", text: $text, axis: .vertical)
                .lineLimit(2...5).textFieldStyle(.roundedBorder).focused($editing)
                .accessibilityIdentifier("status.text")
                .messageReturn()
            HStack {
                Button {
                    picking = true
                } label: {
                    Label("Photo or video", systemImage: "photo.on.rectangle")
                }
                .fileImporter(
                    isPresented: $picking, allowedContentTypes: [.jpeg, .png, .heic, .mpeg4Movie, .quickTimeMovie]
                ) { result in
                    if case .success(let url) = result { file = url }
                }
                Spacer()
                Button("Cancel") { store.panel = nil }.keyboardShortcut(.cancelAction)
                Button("Post…") { confirming = true }
                    .buttonStyle(.borderedProminent).tint(.jade)
                    .disabled(!store.online || StatusFeed.post(text: text, file: file) == nil)
                    .alert("Share this status for 24 hours?", isPresented: $confirming) {
                        Button("Cancel", role: .cancel) {}
                        Button("Post status") {
                            guard store.online, let request = StatusFeed.post(text: text, file: file) else { return }
                            store.send(request)
                            store.panel = nil
                        }
                    } message: {
                        Text(
                            store.demo
                                ? "This demo is local to your Mac."
                                : "Your WhatsApp Status audience may include all contacts. Review Status privacy on your phone before posting."
                        )
                    }
            }
            if !store.online { Text("Reconnect to post a status.").foregroundStyle(.secondary) }
        }.padding(22).frame(width: 430).onAppear { editing = true }
    }
}
