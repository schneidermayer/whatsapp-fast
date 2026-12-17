import AVFoundation

// Core Audio encodes Opus in CAF. WhatsApp voice notes need the same
// packets in Ogg, so copy one second at a time without decoding audio.
struct VoiceNote {
    static let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 24000,
    ]
    let url: URL
    let seconds: Int
    let waveform: Data

    static func finish(_ source: URL, peaks: [UInt8]) async throws -> VoiceNote {
        let failure = CacheFailure("Could not prepare the voice message. Try recording again.")
        var file: AudioFileID?
        guard AudioFileOpenURL(source as CFURL, .readPermission, 0, &file) == noErr, let file else { throw failure }
        defer { AudioFileClose(file) }

        var fmt = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: fmt))
        guard AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, &fmt) == noErr,
            fmt.mFormatID == kAudioFormatOpus, fmt.mSampleRate == 48000, fmt.mChannelsPerFrame == 1,
            fmt.mFramesPerPacket > 0
        else { throw failure }
        var table = AudioFilePacketTableInfo()
        size = UInt32(MemoryLayout.size(ofValue: table))
        guard AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &size, &table) == noErr,
            table.mNumberValidFrames > 0, let skip = UInt16(exactly: table.mPrimingFrames)
        else { throw failure }

        let url = source.deletingPathExtension().appendingPathExtension("ogg")
        try Data().write(to: url, options: .withoutOverwriting)
        var success = false
        defer { if !success { try? FileManager.default.removeItem(at: url) } }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var page = OggStream()
        var head = Data("OpusHead".utf8)
        head.append(contentsOf: [1, 1, UInt8(truncatingIfNeeded: skip), UInt8(skip >> 8), 128, 187, 0, 0, 0, 0, 0])
        try output.write(contentsOf: page.make(head, segments: [19], flags: 2, position: 0))
        let tags = Data("OpusTags".utf8) + Data(repeating: 0, count: 8)
        try output.write(contentsOf: page.make(tags, segments: [16], flags: 0, position: 0))

        let end = table.mNumberValidFrames + Int64(skip)
        let frames = Int64(fmt.mFramesPerPacket)
        var index: Int64 = 0
        var packets = [AudioStreamPacketDescription](repeating: .init(), count: 50)
        var bytes = [UInt8](repeating: 0, count: 65536)
        while index * frames < end {
            try Task.checkCancellation()
            var count: UInt32 = 50
            var length = UInt32(bytes.count)
            guard AudioFileReadPacketData(file, false, &length, &packets, index, &count, &bytes) == noErr,
                count > 0
            else { throw failure }
            var segments: [UInt8] = []
            for p in packets.prefix(Int(count)) {
                segments.append(contentsOf: repeatElement(255, count: Int(p.mDataByteSize / 255)))
                segments.append(UInt8(p.mDataByteSize % 255))
            }
            guard segments.count <= 255 else { throw failure }
            index += Int64(count)
            let position = min(index * frames, end)
            try output.write(
                contentsOf: page.make(
                    Data(bytes.prefix(Int(length))), segments: segments,
                    flags: position == end ? 4 : 0, position: position))
        }
        let wave = (0..<64).map { i in
            let start = peaks.count * i / 64
            return peaks[start..<min(peaks.count, max(start + 1, peaks.count * (i + 1) / 64))].max() ?? 0
        }
        success = true
        return VoiceNote(
            url: url, seconds: max(1, Int((table.mNumberValidFrames + 24000) / 48000)), waveform: Data(wave))
    }
}

private struct OggStream {
    private let serial = UInt32.random(in: 1...UInt32.max)
    private var sequence: UInt32 = 0
    private static let crcTable = (0..<256).map { byte -> UInt32 in
        var crc = UInt32(byte) << 24
        for _ in 0..<8 { crc = (crc << 1) ^ (crc >> 31 == 0 ? 0 : 0x04c1_1db7) }
        return crc
    }

    mutating func make(_ payload: Data, segments: [UInt8], flags: UInt8, position: Int64) -> Data {
        var page = Data("OggS".utf8)
        page.append(contentsOf: [0, flags])
        withUnsafeBytes(of: position.littleEndian) { page.append(contentsOf: $0) }
        withUnsafeBytes(of: serial.littleEndian) { page.append(contentsOf: $0) }
        withUnsafeBytes(of: sequence.littleEndian) { page.append(contentsOf: $0) }
        sequence += 1
        page.append(contentsOf: [0, 0, 0, 0, UInt8(segments.count)])
        page.append(contentsOf: segments)
        page.append(payload)
        let crc = page.reduce(UInt32(0)) { ($0 << 8) ^ Self.crcTable[Int(($0 >> 24) ^ UInt32($1))] }
        withUnsafeBytes(of: crc.littleEndian) { page.replaceSubrange(22..<26, with: $0) }
        return page
    }
}
