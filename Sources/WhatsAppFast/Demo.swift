import Foundation

extension Store {
    func seed(_ db: Database) throws {
        let me = "41790000000@s.whatsapp.net"
        let group = "12000@g.us"
        let names = [
            "Mia Keller", "Jonas Wolf", "Nora Beck", "Sam Berger", "Elena Rossi", "Max Frei", "Cleo Lang", "Luca May",
        ]
        let people = names.enumerated().map {
            Contact(id: "4179000000\($0.offset + 1)@s.whatsapp.net", name: $0.element)
        }
        let mia = people[0].id
        let jonas = people[1].id
        let band = Contact(id: group, name: "Thursday Sessions", group: true, members: [mia, jonas, me], admins: [me])
        let community = Contact(id: "12002@g.us", name: "Outdoor club", group: true, community: "12002@g.us")
        let friends = Contact(
            id: "12001@g.us", name: "Weekend hikes", group: true, members: people.map(\.id), community: community.id)
        try db.save(
            "contacts", Dictionary(uniqueKeysWithValues: (people + [band, friends, community]).map { ($0.id, $0) }))
        try db.save("self", me)
        try db.save(
            "calls",
            [
                CallRecord(id: "1", sender: mia, chat: mia, video: true, time: now - 600, state: "terminate"),
                CallRecord(id: "2", sender: jonas, chat: jonas, video: false, time: now - 90200, state: "missed"),
            ])
        var items = [
            Message(id: "studio", chat: group, sender: mia, time: now - 3800, text: "Studio’s booked for Thursday 🎛️"),
            Message(
                chat: group, sender: me, mine: true, time: now - 3600, text: "Nice! Same room as last time?",
                receipt: "read"),
            Message(
                chat: group, sender: jonas, time: now - 3400, text: "Room B this time. There’s a grand piano in there."),
            Message(
                id: "keys", chat: group, sender: mia, time: now - 3200, text: "Can you bring the little synth too?"),
            Message(
                chat: group, sender: me, mine: true, time: now - 2800, text: "Yep, and the new drum machine 🥁",
                quote: "keys", quoteText: "Can you bring the little synth too?", quoteName: mia,
                reactions: [mia: "❤️", jonas: "🔥"], receipt: "read"),
            Message(
                chat: group, sender: jonas, time: now - 1600, text: "I’ll bring the mics. Shall we start at seven?",
                starred: true),
            Message(chat: group, sender: me, mine: true, time: now - 380, text: "Seven works for me.", receipt: "read"),
            Message(chat: group, sender: mia, time: now - 40, text: "Perfect. See you there! 🙌"),
            Message(chat: friends.id, sender: people[3].id, time: now - 1500, text: "Meet at the trailhead at 9?"),
            Message(chat: statusID, sender: jonas, time: now - 300, text: "Back in the studio 🎹", expires: now + 86100),
        ]
        let snippets = [
            "Just sent you the rough mix 🎧", "Thanks for the lift!", "Coffee on Saturday?", "Sounds good",
            "The tickets are here!", "Safe travels ✈️", "Did you get the photos?", "See you next week",
        ]
        for (i, p) in people.enumerated() {
            items.append(Message(chat: p.id, sender: p.id, time: now - 240 - (i * i * 2000), text: snippets[i]))
        }
        let audio = Message(
            id: "voice", chat: jonas, sender: jonas, time: now - 2300, kind: "voice",
            waveform: Data((0..<64).map { UInt8(8 + ($0 * 37) % 79) }), seconds: 12)
        let link = Message(
            id: "link", chat: mia, sender: mia, time: now - 400, text: "https://example.org/studio",
            card: MessageCard(
                title: "Studio sessions", detail: "example.org", url: URL(string: "https://example.org/studio")))
        try db.ingest([audio, link], unread: false)
        try db.ingest(Array(items.prefix(10)), unread: false)
        try db.ingest(Array(items.dropFirst(10).prefix(2)), unread: true)
        try db.ingest(Array(items.dropFirst(12)), unread: false)
    }

    func simulate(_ r: Request) {
        guard demo else { return }
        if r.type == "createGroup" {
            let jid = "\(now)@g.us"
            contacts[jid] = Contact(
                id: jid, name: r.text ?? "", group: true, members: (r.members ?? []) + [user], admins: [user])
            open(jid)
            return
        }
        guard let chat = r.chat else { return }
        switch r.type {
        case "archive", "pin", "mute":
            let change = ChatSetting(
                chat: chat, archived: r.type == "archive" ? r.active : nil,
                pinned: r.type == "pin" ? r.active : nil, mutedUntil: r.type == "mute" ? r.time : nil)
            receive(Event(type: "settings", settings: [change]))
            return
        case "star":
            receive(Event(type: "star", chat: chat, id: r.message?.id, active: r.active))
            return
        case "markRead":
            receive(Event(type: "markRead", chat: chat, time: r.time, active: r.active))
            return
        default: break
        }
        if r.type == "timer", let seconds = r.timer {
            receive(Event(type: "timers", timers: [chat: seconds]))
            return
        }
        if r.type == "groupAction", var group = contacts[chat] {
            let member = r.members?.first ?? ""
            switch r.kind {
            case "rename": group.name = r.text ?? group.name
            case "add": group.members?.append(member)
            case "remove":
                group.members?.removeAll { $0 == member }
                group.admins?.removeAll { $0 == member }
            case "promote": group.admins?.append(member)
            case "demote": group.admins?.removeAll { $0 == member }
            case "leave":
                group.members = []
                group.admins = []
                selected = nil
                prefs.archived.insert(chat)
            default: break
            }
            contacts[chat] = group
            return
        }
        var m = Message(
            chat: chat, sender: user, mine: true, kind: r.kind ?? "text", text: r.text ?? "",
            mentions: r.mentions, path: r.path, expires: chat == statusID ? now + 86400 : nil, receipt: "read")
        if let seconds = timers[chat] { m.expires = m.time + seconds }
        switch r.type {
        case "poll":
            m.kind = "poll"
            m.poll = Poll(options: r.options ?? [], limit: r.active == true ? 0 : 1)
        case "vote":
            m.kind = "vote"
            m.target = r.message?.id
            m.vote = Ballot(
                choices: (r.options ?? []).map(Poll.hash), timestamp: Int(Date().timeIntervalSince1970 * 1000))
        case "send":
            m.seconds = r.seconds
            m.waveform = r.waveform
            m.quote = r.message?.id
            m.quoteName = r.message?.sender
            m.quoteText = r.message?.preview
            m.filename = r.path.map { URL(fileURLWithPath: $0).lastPathComponent }
        case "forward":
            m.seconds = r.message?.seconds
            m.waveform = r.message?.waveform
            m.thumbnail = r.message?.thumbnail
            m.kind = r.message?.kind ?? "text"
            m.forwarded = true
            m.forwardingScore = (r.message?.forwardingScore ?? 0) + 1
            m.text = r.message?.text ?? ""
            m.path = r.message?.path
            m.filename = r.message?.filename
        case "react", "edit", "delete":
            m.kind = r.type == "react" ? "reaction" : r.type
            m.target = r.message?.id
        default: return
        }
        receive(Event(type: "messages", messages: [m]))
    }
}
