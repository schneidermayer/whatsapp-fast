import AVFoundation
import AppKit
import SQLite3
import XCTest

@testable import WhatsAppFast

final class MediaTests: XCTestCase {
    func testNativeOpusVoiceNote() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Recording.caf")
        do {
            let audio = try AVAudioFile(forWriting: source, settings: VoiceNote.settings)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 48000))
            pcm.frameLength = 48000
            let channel = try XCTUnwrap(pcm.floatChannelData?[0])
            for i in 0..<48000 { channel[i] = 0.1 * sin(Float(i) / 20) }
            for _ in 0..<3 { try audio.write(from: pcm) }
        }
        let note = try await VoiceNote.finish(source, peaks: [1, 25, 50, 100])
        let data = try Data(contentsOf: note.url)
        XCTAssertEqual(note.seconds, 3)
        XCTAssertEqual(note.waveform.count, 64)
        XCTAssertEqual(note.waveform.last, 100)
        XCTAssertTrue(data.starts(with: Data("OggS".utf8)))
        XCTAssertNotNil(data.range(of: Data("OpusHead".utf8)))
        XCTAssertNotNil(data.range(of: Data("OpusTags".utf8)))
        if #available(macOS 26, *) {
            let reader = try AVAudioFile(forReading: note.url)
            XCTAssertEqual(reader.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatOpus)
            XCTAssertEqual(reader.length, 144000)
            let player = try AVAudioPlayer(contentsOf: note.url)
            XCTAssertEqual(player.duration, 3, accuracy: 0.02)
        }
    }

    private func png(width: Int = 256) throws -> Data {
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 128,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testEmbeddedPreviewBoundedAndRemovedWithMessage() async throws {
        var m = Message(chat: "chat", sender: "sender", kind: "image", thumbnail: try png())
        let db = try Database()
        try db.ingest([m], unread: false)
        let stored = try XCTUnwrap(db.message(m.chat, m.id))
        let thumb = await MediaImages.shared.image(stored, pixels: 48)
        XCTAssertEqual(thumb?.width, 48)
        XCTAssertEqual(thumb?.height, 24)
        m.expires = now - 1
        let expired = await MediaImages.shared.image(m, pixels: 48)
        XCTAssertNil(expired)
        try db.ingest([Message(chat: m.chat, sender: m.sender, kind: "delete", target: m.id)], unread: false)
        XCTAssertNil(try db.message(m.chat, m.id)?.thumbnail)
    }

    func testImportOnlyVerifiedLocalThumbnails() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("Message/Media")
        try files.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let file = root.appendingPathComponent("ChatStorage.sqlite")
        let thumb = try png()
        try thumb.write(to: media.appendingPathComponent("valid"))
        try thumb.write(to: root.appendingPathComponent("outside"))
        try files.createSymbolicLink(
            at: media.appendingPathComponent("link"),
            withDestinationURL: root.appendingPathComponent("outside"))
        try (thumb + Data(count: 24576)).write(to: media.appendingPathComponent("large"))
        try png(width: 1025).write(to: media.appendingPathComponent("wide"))
        try Data("invalid".utf8).write(to: media.appendingPathComponent("invalid"))

        var setup = """
            CREATE TABLE ZWACHATSESSION(Z_PK INTEGER PRIMARY KEY, ZARCHIVED INTEGER);
            CREATE TABLE ZWAMESSAGE(ZCHATSESSION INTEGER, ZISFROMME INTEGER, ZSTANZAID TEXT,
                ZMEDIAITEM INTEGER, ZMESSAGETYPE INTEGER);
            CREATE TABLE ZWAMEDIAITEM(Z_PK INTEGER PRIMARY KEY, ZXMPPTHUMBPATH TEXT);
            INSERT INTO ZWACHATSESSION VALUES (1,1),(2,0);
            INSERT INTO ZWAMESSAGE VALUES (1,1,'AAAAAAAAAAAAAAAA',NULL,0),(2,1,'BBBBBBBBBBBBBBBB',NULL,0);
            """
        let cases = [
            "image", "video", "expires", "unsupported", "missingRef", "wrongDirection", "wrongType",
            "existing", "link", "../../outside", "large", "wide", "invalid",
        ]
        var items = [Message]()
        for (i, label) in cases.enumerated() {
            let path = i < 8 ? "valid" : label
            let id = String(format: "%016d", i)
            let kind = ["video", "unsupported"].contains(label) ? label : "image"
            items.append(
                Message(
                    id: id, chat: "first", sender: "them", kind: kind, ref: label == "missingRef" ? nil : "ref",
                    thumbnail: label == "existing" ? Data([1]) : nil, expires: label == "expires" ? now + 600 : nil))
            setup += "INSERT INTO ZWAMEDIAITEM VALUES (\(i),'Media/\(path)');"
            let type = label == "video" || label == "wrongType" ? 2 : 1
            setup += "INSERT INTO ZWAMESSAGE VALUES (1,\(label == "wrongDirection" ? 1 : 0),'\(id)',\(i),\(type));"
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let snapshot = try Data(contentsOf: file)
        let cache = try Database(root: root)
        try cache.ingest(
            items + [Message(id: "AAAAAAAAAAAAAAAA", chat: "first", sender: "me", mine: true)], unread: false)
        XCTAssertThrowsError(try cache.importPreviews(from: file))
        try cache.ingest([Message(id: "BBBBBBBBBBBBBBBB", chat: "second", sender: "me", mine: true)], unread: false)
        let result = try cache.importPreviews(from: file)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.chats, ["first"])
        for (i, item) in items.enumerated() {
            XCTAssertEqual(try cache.message(item.chat, item.id)?.thumbnail, i < 2 ? thumb : item.thumbnail, cases[i])
        }
        XCTAssertEqual(try cache.importPreviews(from: file).count, 0)
        XCTAssertEqual(try cache.archivedChats(from: file), ["first"])
        XCTAssertEqual(try Data(contentsOf: file), snapshot)
    }

    func testVoiceNotesAndPreviewEligibility() {
        var m = Message(chat: "chat", sender: "sender", kind: "audio", ref: #"{"PTT":true,"Seconds":65,"Length":2048}"#)
        XCTAssertTrue(m.mediaDetails?.ptt == true)
        XCTAssertEqual(m.mediaDetails?.seconds, 65)
        XCTAssertFalse(m.permitsPreviewDownload)
        m.kind = "voice"
        m.seconds = 65
        XCTAssertEqual(m.preview, "Voice message · 1:05")
        m.kind = "image"
        XCTAssertTrue(m.permitsPreviewDownload)
        m.kind = "sticker"
        XCTAssertTrue(m.permitsPreviewDownload)
        m.expires = now + 60
        XCTAssertFalse(m.permitsPreviewDownload)
        m.expires = nil
        m.path = "/cache/sticker.webp"
        XCTAssertFalse(m.permitsPreviewDownload)
        m.path = nil
        for ref in [#"{"Length":524289}"#, #"{"Length":0}"#, "invalid"] {
            m.ref = ref
            XCTAssertFalse(m.permitsPreviewDownload)
        }
    }
}
