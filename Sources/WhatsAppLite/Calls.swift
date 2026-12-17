import AppKit
import SwiftUI

struct CallRecord: Codable, Identifiable, Equatable {
    var id: String
    var sender: String
    var chat: String
    var video: Bool
    var time: Int
    var state: String
    var mine = false

    var date: Date { Date(timeIntervalSince1970: TimeInterval(time)) }
    var isGroup: Bool { chat.hasSuffix("@g.us") }
    var title: String { video ? "Video call" : "Voice call" }

    // Late or replayed offers must never revive a closed call. The terminating event
    // can omit the group, camera flag and original caller.
    func merging(_ update: CallRecord) -> CallRecord {
        guard id == update.id else { return self }
        var result = self
        result.video = video || update.video
        result.mine = mine || update.mine
        // The live event for a call placed from another linked device may
        // identify only ourselves. Its history row includes the other party.
        if chat.isEmpty || update.isGroup || (mine && chat == sender && !update.chat.isEmpty) {
            result.chat = update.chat
        }
        if sender.isEmpty { result.sender = update.sender }
        if time <= 0 || (update.time > 0 && update.time < time) { result.time = update.time }
        if state == "offer" || (state == "accept" && update.state == "terminate")
            || (state == "terminate" && ["missed", "reject"].contains(update.state))
        {
            result.state = update.state
        }
        return result
    }

    var deadline: Date { date.addingTimeInterval(60) }

    func ringing(at now: Date) -> Bool {
        !mine && state == "offer" && date.timeIntervalSince(now) <= 5 && now < deadline
    }

    func canDecline(at now: Date) -> Bool {
        ringing(at: now) && !isGroup && !sender.isEmpty && !id.isEmpty
    }

    func detail(at now: Date) -> String {
        switch state {
        case "offer" where ringing(at: now): return "Ringing"
        case "accept": return "Accepted"
        case "reject": return "Declined"
        case "missed": return mine ? "No answer" : "Missed"
        default: return mine ? "Outgoing" : "Incoming"
        }
    }
}

enum CallDestination {
    // WhatsApp's click-to-chat route accepts international phone numbers only.
    // Group JIDs and privacy-preserving LIDs aren't phone numbers.
    static func phone(_ chat: String) -> String? {
        let suffix = "@s.whatsapp.net"
        guard chat.hasSuffix(suffix) else { return nil }
        let number = chat.dropLast(suffix.count)
        guard (5...15).contains(number.count), number.first != "0",
            number.utf8.allSatisfy({ (48...57).contains($0) })
        else { return nil }
        return String(number)
    }

    static func chatURL(_ chat: String) -> URL? {
        phone(chat).flatMap { URL(string: "whatsapp://send/?phone=\($0)") }
    }

    static func webURL(_ chat: String) -> URL {
        let route = phone(chat).map { "send/?phone=\($0)" } ?? ""
        return URL(string: "https://web.whatsapp.com/\(route)")!
    }

    static func callLink(_ input: String) -> URL? {
        let link = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: link),
            parts.scheme == "https", parts.host == "call.whatsapp.com",
            parts.user == nil, parts.password == nil, parts.port == nil,
            parts.percentEncodedPath.wholeMatch(of: #/\/(voice|video)\/[a-zA-Z0-9_-]{22}/#) != nil
        else { return nil }
        return URL(string: "https://call.whatsapp.com" + parts.percentEncodedPath)
    }

    @MainActor static func open(_ store: Store, chat: String = "") {
        guard !store.demo else { return }
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: "net.whatsapp.WhatsApp") else {
            store.error = "Install WhatsApp for Mac and link it to your phone to take calls here."
            return
        }
        let target = chatURL(chat)
        Task {
            do {
                let configuration = NSWorkspace.OpenConfiguration()
                if let target {
                    _ = try await workspace.open([target], withApplicationAt: app, configuration: configuration)
                } else {
                    _ = try await workspace.openApplication(at: app, configuration: configuration)
                }
            } catch {
                store.error = "Couldn’t open WhatsApp. \(error.localizedDescription)"
            }
        }
    }
}

struct IncomingCallBanner: View {
    @ObservedObject var store: Store
    @State private var dismissed: Set<String> = []

    var body: some View {
        if let call = store.calls.first(where: { $0.ringing(at: Date()) && !dismissed.contains($0.id) }) {
            HStack(spacing: 12) {
                Image(systemName: call.video ? "video.fill" : "phone.fill").foregroundStyle(Color.jade)
                Text(store.name(call.chat)).bold().lineLimit(1)
                Text(call.title).foregroundStyle(.secondary)
                Spacer()
                if call.canDecline(at: Date()) {
                    Button("Decline", role: .destructive) {
                        if call.canDecline(at: Date()) { store.rejectCall(call) }
                    }.disabled(!store.online || store.demo)
                }
                Button("Open WhatsApp") { CallDestination.open(store) }
                    .buttonStyle(.borderedProminent).tint(.jade).disabled(store.demo)
                Button {
                    dismissed.insert(call.id)
                } label: {
                    Image(systemName: "xmark")
                }.buttonStyle(.plain).help("Dismiss without declining")
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            .background(Color.jade.opacity(0.09))
            .task(id: call.id) {
                do {
                    try await Task.sleep(for: .seconds(max(0, call.deadline.timeIntervalSinceNow)))
                    dismissed.insert(call.id)
                } catch { /* No longer ringing. */  }
            }
        }
    }
}

private enum CallAction: String, CaseIterable {
    case video = "Video call"
    case voice = "Voice call"
    case share = "Share screen"

    var icon: String {
        switch self {
        case .voice: "phone"
        case .video: "video"
        case .share: "rectangle.on.rectangle"
        }
    }

    var instructions: String {
        switch self {
        case .voice: "Select Voice call in WhatsApp."
        case .video: "Select Video call in WhatsApp."
        case .share: "Start a video call and choose Share screen in the call controls."
        }
    }
}

struct CallButtons: View {
    @ObservedObject var store: Store
    let chat: String
    var expanded = false
    @State private var selected: CallAction?

    var body: some View {
        HStack(spacing: expanded ? 16 : 12) {
            ForEach(CallAction.allCases, id: \.self) { action in
                Button {
                    selected = action
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: action.icon).font(.system(size: expanded ? 20 : 16))
                            .frame(width: 24, height: 24)
                        if expanded { Text(action.rawValue).font(.callout).lineLimit(1).minimumScaleFactor(0.85) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(action.rawValue)
                .help("\(action.rawValue) in WhatsApp")
                .popover(isPresented: Binding(get: { selected == action }, set: { if !$0 { selected = nil } })) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(action.rawValue).font(.headline)
                        Text(store.name(chat)).lineLimit(2)
                        if CallDestination.phone(chat) == nil {
                            Text("Find this chat by name in WhatsApp.").foregroundStyle(.secondary)
                        }
                        Text(action.instructions).fixedSize(horizontal: false, vertical: true)
                        if store.demo {
                            Text("Calling is unavailable in the demo.").foregroundStyle(.secondary)
                        } else {
                            HStack {
                                Link("WhatsApp Web", destination: CallDestination.webURL(chat))
                                Spacer()
                                Button("Open WhatsApp") {
                                    selected = nil
                                    CallDestination.open(store, chat: chat)
                                }.buttonStyle(.borderedProminent).tint(.jade)
                            }
                        }
                    }.frame(width: 260, alignment: .leading).padding()
                }
            }
        }
    }
}
