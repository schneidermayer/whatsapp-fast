import CryptoKit
import SwiftUI

extension Poll {
    static func hash(_ option: String) -> Data { Data(SHA256.hash(data: Data(option.utf8))) }

    func selecting(_ option: String) -> [String] {
        let own = Set(votes?["me"]?.choices ?? [])
        if limit == 1 { return own.contains(Self.hash(option)) ? [] : [option] }
        return options.filter { own.contains(Self.hash($0)) != ($0 == option) }
    }
}

struct NewPollView: View {
    @ObservedObject var store: Store
    let chat: String
    @State private var question = ""
    @State private var fields = ["", ""]
    @State private var multiple = true

    private var title: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var options: [String] {
        fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    private var valid: Bool {
        !title.isEmpty && title.unicodeScalars.count <= 255 && options.count >= 2
            && options.allSatisfy { $0.unicodeScalars.count <= 100 } && Set(options).count == options.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("Cancel") { store.panel = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Text("New poll").font(.headline)
                Spacer()
                Button("Send") {
                    store.send(Request(type: "poll", chat: chat, text: title, active: multiple, options: options))
                    store.panel = nil
                }
                .buttonStyle(.borderedProminent).disabled(!store.online || !valid)
                .accessibilityIdentifier("poll.send")
            }
            Text(store.name(chat)).lineLimit(1).foregroundStyle(.secondary)
            TextField("Ask a question", text: $question).accessibilityIdentifier("poll.question")
            Divider()
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(fields.indices, id: \.self) { i in
                        TextField("Option \(i + 1)", text: $fields[i]).accessibilityIdentifier("poll.option.\(i)")
                    }
                }.padding(3)
            }.frame(height: CGFloat(min(fields.count, 7)) * 36)
            if fields.count < 12 { Button("Add option") { fields.append("") } }
            if Set(options).count != options.count {
                Text("Choose different names for each option.").foregroundStyle(.orange)
            } else if title.unicodeScalars.count > 255 || options.contains(where: { $0.unicodeScalars.count > 100 }) {
                Text("Use up to 255 characters for the question and 100 per option.").foregroundStyle(.orange)
            }
            Toggle("Allow multiple answers", isOn: $multiple).accessibilityIdentifier("poll.multiple")
        }.padding(20).frame(width: 400).textFieldStyle(.roundedBorder)
    }
}

struct PollView: View {
    @ObservedObject var store: Store
    let message: Message
    let poll: Poll
    @State private var showingVotes = false

    var body: some View {
        let votes = poll.votes ?? [:]
        let voters = votes.values.lazy.filter { !$0.choices.isEmpty }.count
        let pending = store.pending.values.contains { $0.type == "vote" && $0.message?.key == message.key }
        VStack(alignment: .leading, spacing: 9) {
            Text(message.text).font(.system(size: 15, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            Label(
                poll.limit == 1 ? "Select one" : poll.limit == 0 ? "Select one or more" : "Select up to \(poll.limit)",
                systemImage: poll.limit == 1 ? "checkmark.circle" : "checklist"
            )
            .font(.caption).foregroundStyle(.secondary)
            ForEach(poll.options.indices, id: \.self) { i in
                let option = poll.options[i]
                let hash = Poll.hash(option)
                let chosen = votes["me"]?.choices.contains(hash) == true
                let count = votes.values.lazy.filter { $0.choices.contains(hash) }.count
                Button {
                    var original = message
                    original.poll?.votes = nil
                    store.send(
                        Request(type: "vote", chat: message.chat, message: original, options: poll.selecting(option)))
                } label: {
                    HStack {
                        Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(chosen ? Color.jade : .secondary)
                        VStack(spacing: 4) {
                            HStack {
                                Text(option).fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                Text("\(count)").monospacedDigit()
                            }
                            ProgressView(value: Double(count), total: Double(max(1, voters))).tint(.jade)
                        }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(
                    !store.online || pending || store.contacts[message.chat]?.members == []
                        || (poll.limit > 1 && !chosen && (votes["me"]?.choices.count ?? 0) >= poll.limit)
                )
                .accessibilityIdentifier("poll.vote.\(message.id).\(i)")
            }
            Divider()
            Button("View votes") { showingVotes = true }
                .buttonStyle(.plain).foregroundStyle(Color.jade).frame(maxWidth: .infinity)
                .popover(isPresented: $showingVotes) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Votes received on this device").font(.headline)
                            ForEach(poll.options.indices, id: \.self) { i in
                                let option = poll.options[i]
                                let hash = Poll.hash(option)
                                let names = votes.filter { $0.value.choices.contains(hash) }.keys.map {
                                    $0 == "me" ? "You" : store.name($0)
                                }.sorted()
                                Text(option).fontWeight(.medium)
                                Text(names.isEmpty ? "No votes" : names.joined(separator: ", ")).foregroundStyle(
                                    .secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding()
                    }.frame(width: 280, height: 240)
                }
        }.frame(maxWidth: 280)
    }
}
