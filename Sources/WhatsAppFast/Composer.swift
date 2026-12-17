import AVFoundation
import SwiftUI

enum Composition {
    static func kind(_ url: URL?) -> String {
        guard let url else { return "text" }
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "webp": return "image"
        case "mp4", "3gp", "mov": return "video"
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
    @State private var recording: VoiceNote?
    @State private var finishing: URL?
    @State private var peaks = [UInt8]()
    @State private var recorder: AVAudioRecorder?
    @FocusState private var focus: Bool

    var body: some View {
        VStack(spacing: 4) {
            if let m = store.edit ?? store.quote {
                HStack {
                    Capsule().fill(Color.jade).frame(width: 3)
                    if m.media { Thumbnail(message: m, size: 40).id(m.key) }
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
                    if let recording {
                        AudioControls(
                            url: file, voice: true, waveform: recording.waveform, seconds: recording.seconds,
                            downloading: false
                        ) {
                            if !Playback.shared.toggle(file) { store.error = "Unable to play the recording." }
                        }
                    } else {
                        Thumbnail(
                            message: Message(
                                chat: chat, sender: store.user, kind: Composition.kind(file),
                                path: file.path), size: 60
                        ).id(file)
                        Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    }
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
                .disabled(store.edit != nil || recorder != nil || finishing != nil).help("Attach a photo or file")
                .keyboardShortcut("u")
                if let recorder {
                    Label(Message.duration(Int(recorder.currentTime)), systemImage: "mic.fill")
                        .foregroundStyle(.red).monospacedDigit()
                        .task {
                            while !Task.isCancelled {
                                recorder.updateMeters()
                                peaks.append(UInt8(max(0, min(100, 100 + 2 * recorder.averagePower(forChannel: 0)))))
                                try? await Task.sleep(for: .milliseconds(100))
                            }
                        }
                    ProgressView(value: Double(peaks.last ?? 0), total: 100).tint(.jade)
                    Button("Cancel", action: clearFile)
                    Button("Stop") {
                        recorder.stop()
                        finishing = recorder.url
                        self.recorder = nil
                    }
                } else if finishing != nil {
                    ProgressView().controlSize(.small)
                    Text("Preparing voice message…")
                    Spacer()
                } else {
                    HStack {
                        TextField("Type a message", text: Binding(get: { draft }, set: updateDraft), axis: .vertical)
                            .textFieldStyle(.plain).accessibilityIdentifier("composer").lineLimit(1...7).focused($focus)
                            .font(.system(size: 14))
                            .messageReturn(onSend: submit)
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
                        .disabled(store.edit != nil).help("Record voice message")
                    }
                }
            }.frame(minHeight: 38)
        }
        .buttonStyle(.plain).padding(.horizontal, 16).padding(.vertical, 8)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL, store.edit == nil, recorder == nil, finishing == nil else {
                return false
            }
            clearFile()
            file = url
            return true
        }
        .onAppear {
            draft = store.drafts[chat] ?? ""
            focus = true
        }
        .onDisappear(perform: clearFile)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            clearFile()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            if (event.object as? NSWindow)?.delegate is AppDelegate, recorder != nil { clearFile() }
        }
        .task(id: finishing) {
            guard let source = finishing else { return }
            defer {
                try? FileManager.default.removeItem(at: source)
                if finishing == source { finishing = nil }
            }
            do {
                let note = try await VoiceNote.finish(source, peaks: peaks)
                guard !Task.isCancelled, store.selected == chat, finishing == source else {
                    try? FileManager.default.removeItem(at: note.url)
                    return
                }
                recording = note
                file = note.url
                peaks = []
                focus = true
            } catch {
                if !Task.isCancelled { store.error = error.localizedDescription }
            }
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
    private func updateDraft(_ text: String) {
        guard text != draft else { return }
        draft = text
        store.setDraft(text, for: chat)
        if !text.isEmpty && focus { store.typingIn(chat) }
    }
    private func mention(_ jid: String) {
        guard let index = draft.lastIndex(of: "@") else { return }
        var alias = store.name(jid)
        if let old = aliases[alias], old != jid { alias += " " + jid.prefix(while: { $0 != "@" }).suffix(4) }
        updateDraft(draft[..<index] + "@" + alias + " ")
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
                    type: "send", chat: chat, text: text, path: file?.path,
                    kind: recording == nil ? Composition.kind(file) : "voice",
                    seconds: recording?.seconds, waveform: recording?.waveform, mentions: ids, message: store.quote))
            if let recording { Playback.shared.stop(recording.url) }
            updateDraft("")
            aliases = [:]
            file = nil
            recording = nil
        }
        cancelReply()
        focus = true
    }
    private func clearFile() {
        recorder?.stop()
        recorder?.deleteRecording()
        recorder = nil
        peaks = []
        if let finishing { try? FileManager.default.removeItem(at: finishing) }
        finishing = nil
        if let recording {
            Playback.shared.stop(recording.url)
            try? FileManager.default.removeItem(at: recording.url)
        }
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
            guard store.selected == chat, store.edit == nil, recorder == nil, finishing == nil, !canSend,
                NSApp.keyWindow?.isVisible == true
            else { return }
            do {
                let url = try store.recordingURL()
                let audio = try AVAudioRecorder(url: url, settings: VoiceNote.settings)
                audio.isMeteringEnabled = true
                guard audio.record() else {
                    audio.deleteRecording()
                    throw CacheFailure("The microphone could not start.")
                }
                peaks = []
                recorder = audio
            } catch { store.error = error.localizedDescription }
        }
    }
}
