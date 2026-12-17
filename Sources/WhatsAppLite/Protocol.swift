import Foundation

let statusID = "status@broadcast"
var now: Int { Int(Date().timeIntervalSince1970) }

struct Contact: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var group: Bool = false
    var members: [String]?
    var admins: [String]?
}

struct Message: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var chat: String
    var sender: String
    var name = ""
    var mine = false
    var time = now
    var kind = "text"
    var text = ""
    var target: String?
    var quote: String?
    var quoteText: String?
    var quoteName: String?
    var forwarded: Bool?
    var mentions: [String]?
    var mentionAliases: [String: String]?
    var filename: String?
    var path: String?
    var ref: String?
    var expires: Int?
    var reactions: [String: String]?
    var edited: Bool?
    var starred: Bool?
    var receipt: String?
    var unread: Bool?

    var media: Bool { ["image", "video", "sticker", "audio", "voice", "document"].contains(kind) }
    var preview: String {
        switch kind {
        case "delete": return "This message was deleted"
        case "image", "video", "sticker", "audio", "voice", "document":
            return [kind.capitalized, text.isEmpty ? (filename ?? "") : text].filter { !$0.isEmpty }.joined(
                separator: " · ")
        default: return text
        }
    }

    var date: Date { Date(timeIntervalSince1970: Double(time)) }
    var key: String { chat + "/" + id }
}

struct Event: Decodable {
    let type: String
    var state, text, chat, sender, id, path, request: String?
    var time: Int?
    var active, video, mine, history: Bool?
    var contacts: [Contact]?
    var messages: [Message]?
    var ids: [String]?
    var `self`: String?
}

struct Request: Encodable {
    let type: String
    var request = UUID().uuidString
    var chat: String?
    var text: String?
    var path: String?
    var kind: String?
    var mentions: [String]?
    var message: Message?
    var members: [String]?
    var sender: String?
    var ids: [String]?
    var active: Bool?
    var id: String?
}

final class Bridge {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let writer = DispatchQueue(label: "wa.write")
    private let reader = DispatchQueue(label: "wa.read")

    func start(root: URL, handle: @escaping (Event) -> Void) throws {
        let local = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("wa-bridge")
        let dev = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(
            ".build/wa-bridge")
        process.executableURL = Bundle.main.bundleURL.pathExtension == "app" ? local : dev
        process.arguments = [root.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        reader.async { [output] in
            let decoder = JSONDecoder()
            var buffer = Data()
            while true {
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: 10) {
                    do { handle(try decoder.decode(Event.self, from: buffer[..<end])) } catch {
                        handle(Event(type: "error", text: "A device update could not be decoded."))
                    }
                    buffer.removeSubrange(...end)
                }
            }
            handle(Event(type: "stopped"))
        }
    }

    func send(_ command: Request) {
        writer.async { [input] in
            guard var line = try? JSONEncoder().encode(command) else { return }
            line.append(10)
            try? input.fileHandleForWriting.write(contentsOf: line)
        }
    }

    func stop() { try? input.fileHandleForWriting.close() }
    deinit { stop() }
}
