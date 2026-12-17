import XCTest

@testable import WhatsAppLite

final class CallsTests: XCTestCase {
    let peer = "12025550100@s.whatsapp.net"
    var offer: CallRecord {
        CallRecord(id: "ring", sender: peer, chat: peer, video: true, time: 100, state: "offer")
    }

    func testChatOpensWithoutDraftOrCall() {
        XCTAssertEqual(CallDestination.chatURL(peer)?.absoluteString, "whatsapp://send/?phone=12025550100")
        XCTAssertEqual(CallDestination.webURL(peer).absoluteString, "https://web.whatsapp.com/send/?phone=12025550100")
        let unsupported = [
            "12025550100@lid", "12345678@g.us", "status@broadcast", "12025550100",
            "12345&text=hello@s.whatsapp.net", "004112345678@s.whatsapp.net",
            "1234567890123456@s.whatsapp.net", "１２３４５@s.whatsapp.net", "",
        ]
        for id in unsupported {
            XCTAssertNil(CallDestination.chatURL(id))
            XCTAssertEqual(CallDestination.webURL(id).absoluteString, "https://web.whatsapp.com/")
        }
    }

    func testLinkFormats() {
        let path = "call.whatsapp.com/video/01234567890123456789_-"
        let voice = "https://call.whatsapp.com/voice/ABCDEFGHIJKLMNOPQRSTUV"
        XCTAssertEqual(CallDestination.callLink(voice)?.absoluteString, voice)
        XCTAssertEqual(CallDestination.callLink(" https://\(path)?src=5\n")?.absoluteString, "https://\(path)")
        for invalid in [
            "http://\(path)", "https://name@\(path)", "https://\(path)/../other",
            "https://\(path)0", "https://call.whatsapp.com/voice/",
            "https://call.whatsapp.com.example.org/video/0123456789012345678901",
            "https://call.whatsapp.com/voice/1234567890123456789%2F",
        ] {
            XCTAssertNil(CallDestination.callLink(invalid))
        }
    }

    func testDeclineWindow() {
        XCTAssertTrue(offer.canDecline(at: offer.date))
        XCTAssertFalse(offer.canDecline(at: offer.date.addingTimeInterval(-15)))
        XCTAssertFalse(offer.canDecline(at: offer.deadline))
        var group = offer
        group.chat = "12345678@g.us"
        XCTAssertTrue(group.ringing(at: offer.date))
        XCTAssertFalse(group.canDecline(at: offer.date))
        var outgoing = offer
        outgoing.mine = true
        XCTAssertFalse(outgoing.ringing(at: offer.date))
        XCTAssertEqual(outgoing.detail(at: offer.date), "Outgoing")
    }

    func testMergeRetainsGroupDetailsAndPreventsReplay() throws {
        var group = offer
        group.chat = "12345678@g.us"
        let ended = CallRecord(
            id: offer.id, sender: "alternate", chat: "alternate", video: false,
            time: 110, state: "terminate")
        let merged = group.merging(ended)
        XCTAssertEqual(merged.state, "terminate")
        XCTAssertEqual(merged.chat, group.chat)
        XCTAssertEqual(merged.sender, group.sender)
        XCTAssertEqual(merged.time, group.time)
        XCTAssertTrue(merged.video)
        XCTAssertEqual(merged.merging(group), merged)
        XCTAssertFalse(merged.canDecline(at: ended.date))
        let encoded = try JSONEncoder().encode(merged)
        XCTAssertEqual(try JSONDecoder().decode(CallRecord.self, from: encoded), merged)
    }

    func testCallOutcomes() {
        var event = offer
        event.state = "accept"
        let answered = offer.merging(event)
        XCTAssertFalse(answered.ringing(at: offer.date))
        event.state = "terminate"
        let ended = answered.merging(event)
        XCTAssertEqual(ended.state, "terminate")
        event.state = "missed"
        XCTAssertEqual(ended.merging(event).detail(at: offer.date), "Missed")
        event.state = "reject"
        XCTAssertEqual(offer.merging(event).merging(ended).detail(at: offer.date), "Declined")
        event.id = "different"
        XCTAssertEqual(offer.merging(event), offer)
    }

    func testOutgoingHistoryFillsInTheRecipient() {
        var outgoing = offer
        outgoing.mine = true
        var history = outgoing
        history.chat = "12025550101@s.whatsapp.net"
        history.state = "terminate"
        XCTAssertEqual(outgoing.merging(history), history)
        XCTAssertEqual(history.merging(outgoing), history)
    }

    @MainActor func testBridgeEventsPopulateAndUpdateRecents() throws {
        let store = Store(demo: true)
        func receive(_ json: String) throws {
            store.receive(try JSONDecoder().decode(Event.self, from: Data(json.utf8)))
        }
        try receive(
            #"{"type":"call","id":"ring","state":"offer","sender":"12025550100@s.whatsapp.net","video":true,"time":100}"#
        )
        try receive(
            #"{"type":"call","id":"older","state":"missed","sender":"self","chat":"abc@g.us","mine":true,"history":true,"time":10}"#
        )
        try receive(#"{"type":"call","id":"ring","state":"reject","time":105}"#)
        XCTAssertEqual(store.calls.map(\.id), ["ring", "older"])
        XCTAssertEqual(store.calls[0].state, "reject")
        XCTAssertEqual(store.calls[0].chat, peer)
        XCTAssertTrue(store.calls[0].video)
        XCTAssertTrue(store.calls[1].mine)
        XCTAssertTrue(store.calls[1].isGroup)
    }
}
