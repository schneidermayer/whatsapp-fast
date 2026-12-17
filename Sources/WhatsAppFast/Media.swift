import AVFoundation
import QuickLook
import SwiftUI

// Older cached rows put voice flags and lengths only in the bridge reference.
struct MediaDetails: Decodable {
    let length: UInt64?
    let seconds: Int?
    let ptt: Bool?
    private enum CodingKeys: String, CodingKey {
        case length = "Length"
        case seconds = "Seconds"
        case ptt = "PTT"
    }
}

extension Message {
    var mediaDetails: MediaDetails? {
        guard let ref else { return nil }
        return try? JSONDecoder().decode(MediaDetails.self, from: Data(ref.utf8))
    }

    var permitsPreviewDownload: Bool {
        guard kind == "image" || kind == "sticker", path == nil, expires == nil, chat != statusID,
            let length = mediaDetails?.length
        else { return false }
        return (1...524288).contains(length)
    }

    var mediaIcon: String {
        switch kind {
        case "voice": return "mic.fill"
        case "audio": return "music.note"
        case "image": return "photo"
        case "video": return "video.fill"
        case "sticker": return "face.smiling"
        default: return "doc.text"
        }
    }
}

actor MediaImages {
    static let shared = MediaImages()

    func image(_ message: Message, pixels: Int) async -> CGImage? {
        guard !Task.isCancelled, (message.expires ?? .max) > now else { return nil }
        if let path = message.path {
            let url = URL(fileURLWithPath: path)
            if message.kind == "video" {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: pixels, height: pixels)
                if let frame = try? await generator.image(at: .zero) { return frame.image }
            } else if ["image", "sticker"].contains(message.kind),
                let src = CGImageSourceCreateWithURL(url as CFURL, nil), let image = scaled(src, pixels)
            {
                return image
            }
        }
        guard let data = message.thumbnail, let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return scaled(src, pixels)
    }

    private func scaled(_ source: CGImageSource, _ pixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary)
    }
}

struct Thumbnail: View {
    let message: Message
    var size: CGFloat? = nil
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                if let size {
                    Image(nsImage: image).resizable().scaledToFill().frame(width: size, height: size)
                } else {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(maxWidth: message.kind == "sticker" ? 144 : 260, maxHeight: 210)
                }
            } else {
                Image(systemName: message.mediaIcon).font(.title2).foregroundStyle(.secondary)
                    .frame(width: size ?? 110, height: size ?? 78).background(.quaternary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .task(id: message.path ?? (message.thumbnail == nil ? nil : message.key)) {
            guard message.thumbnail != nil || message.path != nil else { return }
            if message.kind == "video" { try? await Task.sleep(for: .milliseconds(90)) }
            let cg = await MediaImages.shared.image(message, pixels: Int((size ?? 260) * 2))
            if !Task.isCancelled { image = cg.map { NSImage(cgImage: $0, size: .zero) } }
        }
        .onDisappear { image = nil }
    }
}

@MainActor
struct MediaView: View {
    @ObservedObject var store: Store
    let message: Message
    @State private var preview: URL?
    @State private var openOnDownload = false
    @State private var details: MediaDetails?
    @State private var attempted = false

    private var local: URL? { message.path.map { URL(fileURLWithPath: $0) } }
    private var audio: Bool { message.kind == "voice" || message.kind == "audio" }
    private var downloading: Bool {
        store.pending.values.contains { $0.type == "download" && $0.message?.key == message.key }
    }

    var body: some View {
        Group {
            if audio {
                AudioControls(
                    url: local, voice: message.kind == "voice" || details?.ptt == true, waveform: message.waveform,
                    seconds: message.seconds ?? details?.seconds, downloading: downloading, action: open)
            } else if message.kind == "document" {
                Button(action: open) {
                    HStack {
                        Thumbnail(message: message, size: 44)
                        VStack(alignment: .leading) {
                            Text(message.filename ?? "Document").lineLimit(2).truncationMode(.middle)
                            info
                        }
                        if local == nil { control }
                    }.padding(6).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
            } else {
                Button(action: open) {
                    Thumbnail(message: message)
                        .overlay {
                            if local == nil || message.kind == "video" {
                                control.padding(9).background(.black.opacity(0.5), in: Circle()).foregroundStyle(.white)
                            }
                        }
                        .overlay(alignment: .bottomLeading) {
                            info.padding(4).foregroundStyle(.white).background(.black.opacity(0.55), in: Capsule())
                                .padding(5)
                        }
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let local {
                Button("Save As…") { save(local) }
                Button("Quick Look") { preview = local }
            }
        }
        .quickLookPreview($preview)
        .onChange(of: local) {
            if openOnDownload, let local { show(local) }
        }
        .onDisappear {
            openOnDownload = false
            preview = nil
            if audio, let local { Playback.shared.stop(local) }
        }
        .onAppear { details = message.mediaDetails }
        .task(id: store.prefs.downloadPreviews == true && store.online && local == nil) {
            guard store.prefs.downloadPreviews == true, store.online, !store.demo, !attempted,
                message.permitsPreviewDownload
            else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, !downloading, local == nil,
                store.pending.values.filter({ $0.kind == "preview" }).count < 3
            else { return }
            attempted = true
            store.send(Request(type: "download", chat: message.chat, kind: "preview", message: message))
        }
    }

    @ViewBuilder private var info: some View {
        if let seconds = message.seconds ?? details?.seconds, seconds > 0 {
            Text(Message.duration(seconds)).font(.caption.monospacedDigit())
        } else if let bytes = details?.length, bytes > 0, local == nil {
            Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)).font(.caption)
        }
    }

    @ViewBuilder private var control: some View {
        if downloading {
            ProgressView().controlSize(.small)
        } else {
            Image(systemName: local == nil ? "arrow.down" : "play.fill").font(.title3)
        }
    }

    private func open() {
        guard (message.expires ?? .max) > now else { return }
        if let local, FileManager.default.fileExists(atPath: local.path) {
            show(local)
        } else if message.ref != nil {
            openOnDownload = true
            if !downloading { store.send(Request(type: "download", chat: message.chat, message: message)) }
        } else {
            store.error = "The attachment is unavailable on this device."
        }
    }

    private func show(_ file: URL) {
        openOnDownload = false
        guard (message.expires ?? .max) > now else { return }
        if !audio || !Playback.shared.toggle(file) { preview = file }
    }

    private func save(_ local: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = message.filename ?? local.lastPathComponent
        if panel.runModal() == .OK, let url = panel.url {
            do { try FileManager.default.copyItem(at: local, to: url) } catch {
                store.error = error.localizedDescription
            }
        }
    }
}

@MainActor
final class Playback: ObservableObject {
    static let shared = Playback()
    @Published private(set) var player: AVAudioPlayer?
    @Published private(set) var rate: Float = 1

    func toggle(_ url: URL) -> Bool {
        if player?.url != url {
            player?.stop()
            player = try? AVAudioPlayer(contentsOf: url)
            player?.enableRate = true
            player?.rate = rate
        }
        guard let player else { return false }
        objectWillChange.send()
        if player.isPlaying {
            player.pause()
            return true
        }
        return player.play()
    }

    func stop(_ url: URL) {
        guard player?.url == url else { return }
        player?.stop()
        player = nil
    }

    func cycleRate() {
        rate = rate == 2 ? 1 : rate + 0.5
        player?.rate = rate
    }
}

@MainActor
struct AudioControls: View {
    let url: URL?
    let voice: Bool
    let waveform: Data?
    let seconds: Int?
    let downloading: Bool
    let action: () -> Void
    @ObservedObject private var playback = Playback.shared
    @State private var elapsed: TimeInterval = 0

    var body: some View {
        let player = playback.player?.url == url ? playback.player : nil
        HStack(spacing: 8) {
            Button(action: action) {
                if downloading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: player?.isPlaying == true ? "pause.fill" : "play.fill")
                        .font(.title2).foregroundStyle(Color.jade)
                }
            }.help(player?.isPlaying == true ? "Pause" : "Play")
            VStack(alignment: .leading, spacing: 2) {
                progress(player)
                HStack {
                    Label(voice ? "Voice message" : "Audio", systemImage: voice ? "mic.fill" : "music.note")
                    Spacer()
                    if player != nil, elapsed > 0 {
                        Text(Message.duration(Int(elapsed))).monospacedDigit()
                    } else if let seconds, seconds > 0 {
                        Text(Message.duration(seconds)).monospacedDigit()
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }
            if voice {
                Button(String(format: "%g×", playback.rate)) { playback.cycleRate() }
                    .font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.quaternary, in: Capsule()).help("Playback speed")
            }
        }
        .frame(maxWidth: 250)
        .buttonStyle(.plain)
        .task(id: player?.isPlaying == true) {
            guard let player else {
                elapsed = 0
                return
            }
            while player.isPlaying {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                elapsed = player.currentTime
            }
        }
    }

    private func progress(_ player: AVAudioPlayer?) -> some View {
        GeometryReader { geo in
            Canvas { context, size in
                let progress = player.map { elapsed / max(0.01, $0.duration) } ?? 0
                var bars = Path()
                if let waveform, !waveform.isEmpty {
                    let width = size.width / CGFloat(waveform.count)
                    for (i, peak) in waveform.enumerated() {
                        let height = max(2, min(size.height, CGFloat(peak) * size.height / 100))
                        let rect = CGRect(
                            x: width * CGFloat(i), y: (size.height - height) / 2, width: max(1, width - 1),
                            height: height)
                        bars.addRoundedRect(in: rect, cornerSize: CGSize(width: 1, height: 1))
                    }
                } else {
                    bars.addRect(CGRect(x: 0, y: size.height / 2 - 1.5, width: size.width, height: 3))
                }
                context.fill(bars, with: .color(.secondary.opacity(0.55)))
                context.clip(to: Path(CGRect(x: 0, y: 0, width: progress * size.width, height: size.height)))
                context.fill(bars, with: .color(.jade))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { gesture in
                    guard let player else { return }
                    player.currentTime = player.duration * min(1, max(0, gesture.location.x / max(1, geo.size.width)))
                    elapsed = player.currentTime
                })
        }.frame(height: 22)
    }
}
