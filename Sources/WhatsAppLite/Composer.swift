import AVFoundation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct MediaView: View {
    @ObservedObject var store: Store
    let message: Message
    @State private var preview: URL?
    @State private var thumbnail: NSImage?
    var body: some View {
        let local = message.path.map { URL(fileURLWithPath: $0) }
        Button {
            if let local, FileManager.default.fileExists(atPath: local.path) {
                preview = local
            } else {
                store.send(Request(type: "download", chat: message.chat, message: message))
            }
        } label: {
            if let thumbnail {
                Image(nsImage: thumbnail).resizable().scaledToFit().frame(maxWidth: 240, maxHeight: 210).clipShape(
                    RoundedRectangle(cornerRadius: 7))
            } else {
                Label(
                    message.filename?.isEmpty == false ? message.filename! : message.kind.capitalized,
                    systemImage: local == nil ? "arrow.down.circle" : "doc.text.magnifyingglass"
                )
                .lineLimit(2).padding(6)
            }
        }.buttonStyle(.plain)
            .contextMenu {
                if let local {
                    Button("Save As…") {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue =
                            message.filename?.isEmpty == false ? message.filename! : local.lastPathComponent
                        if panel.runModal() == .OK, let url = panel.url {
                            do { try FileManager.default.copyItem(at: local, to: url) } catch {
                                store.error = error.localizedDescription
                            }
                        }
                    }
                }
            }
            .quickLookPreview($preview)
            .task(id: local) {
                thumbnail = nil
                guard let local, ["sticker", "image"].contains(message.kind) else { return }
                let cg = await Task.detached(priority: .utility) { () -> CGImage? in
                    guard let src = CGImageSourceCreateWithURL(local as CFURL, nil) else { return nil }
                    return CGImageSourceCreateThumbnailAtIndex(
                        src, 0,
                        [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceThumbnailMaxPixelSize: 480,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                        ] as CFDictionary)
                }.value
                if !Task.isCancelled, let cg { thumbnail = NSImage(cgImage: cg, size: .zero) }
            }
    }
}

enum Composition {
    static func kind(_ url: URL?) -> String {
        guard let url else { return "text" }
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg", "png": return "image"
        case "mp4", "3gp": return "video"
        case "aac", "mp3", "m4a", "ogg", "opus": return "audio"
        default: return "document"
        }
    }

    static func encode(_ draft: String, names: [String: String]) -> (String, [String]) {
        var text = draft
        var mentions = [String]()
        for (alias, jid) in names.sorted(by: { $0.key.count > $1.key.count }) {
            let token = "@" + alias
            if text.contains(token) {
                text = text.replacingOccurrences(of: token, with: "@" + jid.prefix(while: { $0 != "@" }))
                mentions.append(jid)
            }
        }
        return (text, mentions)
    }
}

extension View {
    func messageReturn(onSend: (() -> Void)? = nil) -> some View {
        onKeyPress(.return, phases: .down) { press in
            let editor = NSApp.currentEvent?.window?.firstResponder as? NSTextView
            guard editor?.hasMarkedText() != true else { return .ignored }
            if press.modifiers.contains(.shift) {
                guard let editor else { return .ignored }
                editor.insertText("\n", replacementRange: editor.selectedRange())
            } else {
                guard let onSend else { return .ignored }
                onSend()
            }
            return .handled
        }
    }
}

struct Composer: View {
    @ObservedObject var store: Store
    let chat: String
    @State private var draft = ""
    @State private var file: URL?
    @State private var aliases = [String: String]()
    @State private var recording: URL?
    @State private var recorder: AVAudioRecorder?
    @FocusState private var focus: Bool

    var body: some View {
        VStack(spacing: 4) {
            if let m = store.edit ?? store.quote {
                HStack {
                    Capsule().fill(Color.jade).frame(width: 3)
                    VStack(alignment: .leading) {
                        Text(store.edit != nil ? "Edit message" : store.name(m.sender)).bold().foregroundStyle(
                            Color.jade)
                        Text(m.preview).lineLimit(1)
                    }
                    Spacer()
                    Button {
                        cancelReply()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }.frame(height: 42)
            }
            if let file {
                HStack {
                    Label(file.lastPathComponent, systemImage: "paperclip").lineLimit(1)
                    Spacer()
                    Button {
                        clearFile()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }.padding(6)
            }
            if let needle = mentionQuery {
                ForEach(
                    (store.contacts[chat]?.members ?? []).filter {
                        $0 != store.user && (needle.isEmpty || store.name($0).localizedCaseInsensitiveContains(needle))
                    }.prefix(5), id: \.self
                ) { jid in
                    Button {
                        mention(jid)
                    } label: {
                        HStack {
                            Avatar(store: store, jid: jid, size: 22)
                            Text(store.name(jid))
                            Spacer()
                        }.contentShape(Rectangle())
                    }
                }
            }
            HStack(spacing: 12) {
                Button {
                    attach()
                } label: {
                    Image(systemName: "plus").font(.system(size: 20))
                }
                .disabled(store.edit != nil || recorder != nil).help("Attach a photo or file").keyboardShortcut("u")
                if let recorder {
                    Label("Recording audio", systemImage: "waveform").foregroundStyle(.red)
                    Spacer()
                    Button("Cancel") {
                        recorder.stop()
                        recorder.deleteRecording()
                        self.recorder = nil
                    }
                    Button("Stop") {
                        recorder.stop()
                        file = recorder.url
                        recording = file
                        self.recorder = nil
                    }
                } else {
                    HStack {
                        TextField("Type a message", text: $draft, axis: .vertical)
                            .textFieldStyle(.plain).accessibilityIdentifier("composer").lineLimit(1...7).focused($focus)
                            .font(.system(size: 14))
                            .messageReturn(onSend: submit)
                            .onChange(of: draft) {
                                if !draft.isEmpty && focus { store.typingIn(chat) }
                                if store.edit == nil { store.drafts[chat] = draft }
                            }
                        Button {
                            focus = true
                            NSApp.orderFrontCharacterPalette(nil)
                        } label: {
                            Image(systemName: "face.smiling").font(.system(size: 17))
                        }
                    }.padding(.horizontal, 12).padding(.vertical, 8).background(
                        Color.panel, in: RoundedRectangle(cornerRadius: 17)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 17).stroke(.quaternary))
                    if canSend {
                        Button {
                            submit()
                        } label: {
                            Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)).foregroundStyle(
                                Color.jade)
                        }.accessibilityIdentifier("send").help("Send")
                    } else {
                        Button {
                            record()
                        } label: {
                            Image(systemName: "mic").font(.system(size: 18))
                        }
                        .disabled(store.edit != nil).help("Record audio")
                    }
                }
            }.frame(minHeight: 38)
        }
        .buttonStyle(.plain).padding(.horizontal, 16).padding(.vertical, 8)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL, store.edit == nil else { return false }
            clearFile()
            file = url
            return true
        }
        .onAppear {
            draft = store.drafts[chat] ?? ""
            focus = true
        }
        .onDisappear {
            recorder?.stop()
            recorder?.deleteRecording()
            recorder = nil
            clearFile()
        }
        .onChange(of: store.quote) { if store.quote != nil { focus = true } }
        .onChange(of: store.edit) {
            if let edit = store.edit {
                draft = edit.text
                clearFile()
                focus = true
            } else {
                draft = store.drafts[chat] ?? ""
            }
        }
    }

    private var canSend: Bool { file != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var mentionQuery: String? {
        guard chat.hasSuffix("@g.us"), store.edit == nil, let index = draft.lastIndex(of: "@") else { return nil }
        let tail = String(draft[draft.index(after: index)...])
        return tail.contains(where: \.isWhitespace) ? nil : tail
    }
    private func mention(_ jid: String) {
        guard let index = draft.lastIndex(of: "@") else { return }
        var alias = store.name(jid)
        if let old = aliases[alias], old != jid { alias += " " + jid.prefix(while: { $0 != "@" }).suffix(4) }
        draft = draft[..<index] + "@" + alias + " "
        aliases[alias] = jid
        focus = true
    }
    private func cancelReply() {
        store.edit = nil
        store.quote = nil
    }
    private func submit() {
        guard canSend, store.online else { return }
        if let edit = store.edit {
            store.send(Request(type: "edit", chat: chat, text: draft, message: edit))
        } else {
            let (text, ids) = Composition.encode(draft, names: aliases)
            store.send(
                Request(
                    type: "send", chat: chat, text: text, path: file?.path, kind: Composition.kind(file),
                    mentions: ids, message: store.quote))
            draft = ""
            store.drafts[chat] = nil
            aliases = [:]
            file = nil
            recording = nil
        }
        cancelReply()
        focus = true
    }
    private func clearFile() {
        if let recording { try? FileManager.default.removeItem(at: recording) }
        recording = nil
        file = nil
    }
    private func attach() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            clearFile()
            file = panel.url
            focus = true
        }
    }
    private func record() {
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            store.error = "Install the app to record audio."
            return
        }
        Task { @MainActor in
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                store.error = "Allow microphone access in System Settings to record audio."
                return
            }
            guard store.selected == chat else { return }
            do {
                let url = try store.recordingURL()
                let audio = try AVAudioRecorder(
                    url: url,
                    settings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
                        AVEncoderBitRateKey: 64000,
                    ])
                guard audio.record() else { throw CacheFailure("The microphone could not start.") }
                recorder = audio
            } catch { store.error = error.localizedDescription }
        }
    }
}
