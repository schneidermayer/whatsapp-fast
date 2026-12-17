import AVFoundation
import AppKit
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

    func testEmbeddedPreviewBoundedAndRemovedWithMessage() async throws {
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 128,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        var m = Message(
            chat: "chat", sender: "sender", kind: "image",
            thumbnail: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])))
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
