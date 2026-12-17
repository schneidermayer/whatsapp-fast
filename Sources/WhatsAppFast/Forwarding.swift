import Foundation

extension Message {
    var canShare: Bool {
        (expires ?? .max) > now && (kind == "text" || media && (ref != nil || path != nil))
    }
}

enum Forwarding {
    static let maxMessages = 10

    static func limit(_ messages: [Message]) -> Int {
        messages.contains { ($0.forwardingScore ?? 0) >= 5 } ? 1 : 5
    }

    static func canSelect(_ id: String, in selected: Set<String>, for messages: [Message]) -> Bool {
        if selected.contains(id) { return true }
        guard selected.count < limit(messages), id != statusID else { return false }
        return !id.hasSuffix("@g.us") || !messages.contains { $0.forwarded == true }
            || !selected.contains { $0.hasSuffix("@g.us") }
    }
}

extension Store {
    func forward(_ messages: [Message], to chats: Set<String>) {
        guard online, !chats.isEmpty, (1...Forwarding.maxMessages).contains(messages.count),
            chats.allSatisfy({ Forwarding.canSelect($0, in: chats.subtracting([$0]), for: messages) }),
            messages.allSatisfy({ item in
                item.canShare && thread.contains { $0.key == item.key && $0.canShare && $0.text == item.text }
            })
        else {
            panel = nil
            error = "Check your selection. A message or recipient may no longer be available."
            return
        }
        panel = nil
        for chat in chats {
            for message in messages {
                send(Request(type: "forward", chat: chat, message: message))
            }
        }
        if chats.count == 1, let chat = chats.first { open(chat) }
    }
}
