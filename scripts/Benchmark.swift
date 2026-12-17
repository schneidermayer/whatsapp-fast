import Foundation

@main
struct Benchmark {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try Database(root: root)
        var messages = [Message]()
        for chat in 0..<50 {
            for i in 0..<200 {
                let text = i == 150 ? "See you in the studio" : "Message number \(i)"
                messages.append(Message(chat: "\(chat)@g.us", sender: "123@lid", time: now - 200 + i, text: text))
            }
        }
        let start = DispatchTime.now()
        try db.ingest(messages, unread: false)
        print("Insert 10,000 rows: \(elapsed(start)) ms")
        var chats = [Double]()
        var searches = [Double]()
        for i in 0..<100 {
            let switchStart = DispatchTime.now()
            let page = try db.list(chat: "\(i % 50)@g.us")
            chats.append(elapsed(switchStart))
            precondition(page.count == 80)
            let searchStart = DispatchTime.now()
            let results = try db.list(search: "studio")
            searches.append(elapsed(searchStart))
            precondition(results.count == 50)
        }
        for (name, values) in [("80 messages", chats), ("Search", searches)] {
            let sorted = values.sorted()
            print(String(format: "%@ median %.3f ms, p95 %.3f ms", name, (sorted[49] + sorted[50]) / 2, sorted[94]))
        }
    }

    static func elapsed(_ start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
    }
}
