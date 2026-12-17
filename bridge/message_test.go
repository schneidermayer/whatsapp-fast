package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image"
	"image/png"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

const (
	meJID     = "155500001@s.whatsapp.net"
	peerJID   = "155500002@s.whatsapp.net"
	groupJID  = "100-20@g.us"
	statusJID = "status@broadcast"
)

type fakeMessages struct {
	out         []event
	sent        *waE2E.Message
	destination string
	uploaded    []byte
	mediaType   whatsmeow.MediaType
	fail        bool
}

func (f *fakeMessages) SendMessage(_ context.Context, to types.JID, m *waE2E.Message, _ ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
	if f.fail {
		return whatsmeow.SendResponse{}, errors.New("fake network failure")
	}
	f.sent, f.destination = m, to.String()
	return whatsmeow.SendResponse{Timestamp: time.Now(), ID: "outgoing"}, nil
}
func (f *fakeMessages) UploadReader(_ context.Context, r io.Reader, _ io.ReadWriteSeeker, mt whatsmeow.MediaType) (whatsmeow.UploadResponse, error) {
	f.mediaType = mt
	f.uploaded, _ = io.ReadAll(r)
	return whatsmeow.UploadResponse{DirectPath: "/example", MediaKey: make([]byte, 32), FileSHA256: make([]byte, 32),
		FileEncSHA256: make([]byte, 32), FileLength: uint64(len(f.uploaded))}, nil
}
func (f *fakeMessages) DownloadToFile(_ context.Context, m whatsmeow.DownloadableMessage, file whatsmeow.File) error {
	if m.GetDirectPath() != "/example" {
		return errors.New("bad media pointer")
	}
	_, err := file.Write(f.uploaded)
	if f.fail {
		return errors.New("fake partial download")
	}
	return err
}
func messagesForTest(t testing.TB) (*messageService, *fakeMessages) {
	t.Helper()
	me, _ := types.ParseJID(meJID)
	client := &whatsmeow.Client{Store: &store.Device{ID: &me}}
	fake := &fakeMessages{}
	s, err := newMessageService(client, t.TempDir(), func(e any) { fake.out = append(fake.out, e.(event)) })
	if err != nil {
		t.Fatal(err)
	}
	s.transport = fake
	s.setGroupMode(groupJID, types.AddressingModePN)
	return s, fake
}

func (f *fakeMessages) send(t *testing.T, s *messageService, r Request) *Message {
	t.Helper()
	f.out = nil
	r.Request = "test-request"
	if err := s.handle(t.Context(), r); err != nil {
		t.Fatal(err)
	}
	if f.destination != r.Chat || len(f.out) != 2 || f.out[0]["type"] != "messages" ||
		f.out[1]["type"] != "ack" || f.out[1]["request"] != r.Request || f.out[1]["id"] != "outgoing" {
		t.Fatalf("bad event sequence: %#v", f.out)
	}
	m := f.out[0]["messages"].([]*Message)[0]
	if !m.Mine || m.ID != "outgoing" || m.Sender != meJID || m.Chat != r.Chat {
		t.Fatalf("wrong echo: %+v", m)
	}
	return m
}

func TestGroupQuoteMentionsForwardAndReaction(t *testing.T) {
	s, f := messagesForTest(t)
	m := &Message{ID: "first", Chat: groupJID, Sender: peerJID, Kind: "text", Text: "Lunch?"}
	reply := f.send(t, s, Request{Type: "send", Message: m, Chat: groupJID, Text: "@155500002 yes!", Mentions: []string{peerJID}})
	if reply.Quote != "first" || reply.QuoteText != "Lunch?" || reply.QuoteName != peerJID ||
		len(reply.Mentions) != 1 || reply.Mentions[0] != peerJID {
		t.Fatal(reply)
	}
	forward := f.send(t, s, Request{Type: "forward", Message: reply, Chat: peerJID})
	if !forward.Forwarded || forward.Quote != "" || forward.Mentions != nil || forward.Text != reply.Text {
		t.Fatal(forward)
	}
	for _, emoji := range []string{"👍🏾", ""} {
		reaction := f.send(t, s, Request{Type: "react", Message: m, Chat: groupJID, Text: emoji})
		if reaction.Kind != "reaction" || reaction.Text != emoji || reaction.Target != "first" ||
			f.sent.ReactionMessage.Key.GetParticipant() != peerJID || f.sent.ReactionMessage.Key.GetFromMe() {
			t.Fatal(reaction)
		}
	}
	edit := f.send(t, s, Request{Type: "edit", Message: reply, Chat: groupJID, Text: "Dinner?"})
	if edit.Kind != "edit" || edit.Text != "Dinner?" || edit.Target != reply.ID {
		t.Fatal(edit)
	}
	revoked := f.send(t, s, Request{Type: "delete", Message: reply, Chat: groupJID})
	if revoked.Kind != "delete" || revoked.Target != reply.ID {
		t.Fatal(revoked)
	}
}

func TestStatusPostExpiryAndPrivateReply(t *testing.T) {
	s, f := messagesForTest(t)
	post := f.send(t, s, Request{Type: "send", Chat: statusJID, Text: "Coffee!"})
	if post.Expires != post.Time+86400 || f.sent.ExtendedTextMessage.GetBackgroundArgb() == 0 {
		t.Fatal(post)
	}
	post.Sender, post.Mine = peerJID, false
	reply := f.send(t, s, Request{Type: "send", Chat: peerJID, Message: post, Text: "☕️"})
	if reply.Quote != post.ID || reply.Expires != 0 || f.sent.ExtendedTextMessage.ContextInfo.GetRemoteJID() != statusJID {
		t.Fatal(reply)
	}
	before := time.Now().Add(-25 * time.Hour)
	evt := &events.Message{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: types.StatusBroadcastJID}, ID: "stale", Timestamp: before},
		Message: &waE2E.Message{Conversation: new("expired")}}
	if s.convert(evt, true) != nil {
		t.Fatal("expired status was retained")
	}
}

func TestInvalidCommandsNeverSend(t *testing.T) {
	s, f := messagesForTest(t)
	msg := &Message{ID: "m", Sender: peerJID, Chat: peerJID, Kind: "text", Text: "hello"}
	status := &Message{ID: "s", Sender: peerJID, Chat: statusJID, Kind: "text", Text: "hello"}
	expired := &Message{ID: "e", Sender: peerJID, Chat: peerJID, Kind: "text", Text: "hello", Expires: 1}
	for _, r := range []Request{
		{Type: "send", Chat: peerJID, Text: "  "},
		{Type: "send", Chat: "bad", Text: "hello"},
		{Type: "send", Chat: groupJID, Message: msg, Text: "wrong chat"},
		{Type: "send", Chat: groupJID, Mentions: []string{statusJID}, Text: "@status"},
		{Type: "send", Chat: statusJID, Message: status, Text: "should be private"},
		{Type: "react", Chat: statusJID, Message: status, Text: "😎"},
		{Type: "delete", Chat: peerJID, Message: msg},
		{Type: "edit", Chat: peerJID, Message: msg, Text: "no"},
		{Type: "forward", Chat: groupJID, Message: expired},
		{Type: "download", Chat: peerJID, Message: msg},
		{Type: "send", Chat: peerJID, Kind: "image", Path: t.TempDir()},
		{Type: "react", Chat: peerJID},
	} {
		if s.handle(t.Context(), r) == nil || f.sent != nil || len(f.out) != 0 {
			t.Fatalf("accepted invalid request: %+v", r)
		}
	}
	f.fail = true
	if s.handle(t.Context(), Request{Type: "send", Chat: peerJID, Text: "test"}) == nil || len(f.out) != 0 {
		t.Fatal("failed send acknowledged")
	}
}

func TestAttachmentRoundTrip(t *testing.T) {
	for _, test := range []struct {
		kind, ext string
		mt        whatsmeow.MediaType
	}{
		{"image", ".jpg", whatsmeow.MediaImage},
		{"video", ".mp4", whatsmeow.MediaVideo},
		{"audio", ".m4a", whatsmeow.MediaAudio},
		{"voice", ".ogg", whatsmeow.MediaAudio},
		{"document", ".pdf", whatsmeow.MediaDocument},
		{"sticker", ".webp", whatsmeow.MediaImage},
	} {
		t.Run(test.kind, func(t *testing.T) {
			s, f := messagesForTest(t)
			path := filepath.Join(t.TempDir(), "file"+test.ext)
			payload := []byte("attachment bytes")
			if err := os.WriteFile(path, payload, 0600); err != nil {
				t.Fatal(err)
			}
			quote := &Message{ID: "secretID", Chat: groupJID, Sender: peerJID, Kind: "text", Text: "secret quote"}
			sent := f.send(t, s, Request{Type: "send", Chat: groupJID, Kind: test.kind, Path: path, Text: "caption", Message: quote})
			if !bytes.Equal(f.uploaded, payload) || f.mediaType != test.mt || sent.Ref == "" || strings.Contains(sent.Ref, "secret") ||
				sent.Path != path || sent.Quote != "secretID" {
				t.Fatal(sent)
			}
			if test.kind == "voice" && !f.sent.AudioMessage.GetPTT() {
				t.Fatal("voice note flag lost")
			}
			// Persist/read the same JSON as the Swift app and forward with no
			// reference to the source file, title, quote or group.
			data, err := json.Marshal(sent)
			if err != nil {
				t.Fatal(err)
			}
			var loaded Message
			if err = json.Unmarshal(data, &loaded); err != nil {
				t.Fatal(err)
			}
			loaded.Path = ""
			forwarded := f.send(t, s, Request{Type: "forward", Chat: peerJID, Message: &loaded})
			if !forwarded.Forwarded || forwarded.Quote != "" || forwarded.Ref == "" || forwarded.Path != "" {
				t.Fatal(forwarded)
			}
			forwarded.Filename = "../../launch.command"
			r := Request{Type: "download", Chat: peerJID, Message: forwarded}
			f.fail = true
			if s.handle(t.Context(), r) == nil {
				t.Fatal("expected download failure")
			}
			files, err := os.ReadDir(s.mediaDir)
			if err != nil || len(files) != 0 {
				t.Fatal("partial download left behind")
			}
			f.fail = false
			if err = s.handle(t.Context(), r); err != nil {
				t.Fatal(err)
			}
			e := f.out[len(f.out)-1]
			local := e["path"].(string)
			if e["type"] != "media" || e["id"] != forwarded.ID || filepath.Dir(local) != s.mediaDir || filepath.Ext(local) != test.ext {
				t.Fatal(e)
			}
			info, err := os.Stat(local)
			if err != nil || info.Mode().Perm() != 0600 {
				t.Fatal("incorrect file permissions")
			}
			content, err := os.ReadFile(local)
			if err != nil || !bytes.Equal(content, payload) {
				t.Fatal("downloaded file changed")
			}
		})
	}
}

func TestViewOnceAndHistoryReactions(t *testing.T) {
	s, _ := messagesForTest(t)
	peer, _ := parseJID(peerJID)
	evt := &events.Message{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: peer, Sender: peer}, ID: "private", Timestamp: time.Now()},
		Message: &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: new("private content"), DirectPath: new("/file"), ViewOnce: new(true)}}}
	m := s.convert(evt, false).(*Message)
	if m.Kind != "unsupported" || m.Ref != "" || strings.Contains(m.Text, "private content") {
		t.Fatal(m)
	}
	evt.Message = &waE2E.Message{Conversation: new("ok")}
	evt.SourceWebMsg = &waWeb.WebMessageInfo{Reactions: []*waWeb.Reaction{
		{Key: &waCommon.MessageKey{ID: new("r"), FromMe: new(true)}, Text: new("❤️")},
		{Key: &waCommon.MessageKey{ID: new("r2")}, Text: new("🤠")},
	}}
	reactions := s.reactions(evt)
	if len(reactions) != 2 || reactions[0].(*Message).Sender != meJID || reactions[1].(*Message).Sender != peerJID {
		t.Fatal(reactions)
	}
	evt.SourceWebMsg.EphemeralExpirationTimestamp = new(uint64(1))
	if s.convert(evt, true) != nil {
		t.Fatal("retained expired synced message")
	}
}

func TestDisappearingTimerSurvivesRestartAndOldSync(t *testing.T) {
	s, _ := messagesForTest(t)
	s.setTimer(groupJID, 86400, 5000)
	s.setTimer(groupJID, 0, 4999)
	s.close()
	loaded, err := newMessageService(s.client, filepath.Dir(s.timerPath), s.emit)
	if err != nil {
		t.Fatal(err)
	}
	f := &fakeMessages{}
	loaded.transport = f
	loaded.emit = func(e any) { f.out = append(f.out, e.(event)) }
	sent := f.send(t, loaded, Request{Type: "send", Chat: groupJID, Text: "one day"})
	if sent.Expires != sent.Time+86400 || f.sent.ExtendedTextMessage.ContextInfo.GetEphemeralSettingTimestamp() != 5000 {
		t.Fatal(sent)
	}
	loaded.setTimer(groupJID, 0, 5001)
	sent = f.send(t, loaded, Request{Type: "send", Chat: groupJID, Text: "no timer"})
	if sent.Expires != 0 {
		t.Fatal(sent)
	}
}

func BenchmarkConvertText(b *testing.B) {
	s, _ := messagesForTest(b)
	peer, _ := parseJID(peerJID)
	evt := &events.Message{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: peer, Sender: peer}, ID: "hello", Timestamp: time.Now()},
		Message: &waE2E.Message{Conversation: new("hello world")}}
	b.ReportAllocs()
	for b.Loop() {
		s.convert(evt, true)
	}
}

type mappedMember struct{ store.LIDStore }

func (mappedMember) GetLIDForPN(_ context.Context, id types.JID) (types.JID, error) {
	if id.String() == peerJID {
		return parseJID("7799@lid")
	}
	return types.EmptyJID, nil
}
func (mappedMember) GetPNForLID(_ context.Context, id types.JID) (types.JID, error) {
	if id.String() == "7799@lid" {
		return parseJID(peerJID)
	}
	return types.EmptyJID, nil
}

func TestGroupAddressingUsesPrivateIDs(t *testing.T) {
	s, f := messagesForTest(t)
	s.setGroupMode(groupJID, types.AddressingModeLID)
	s.client.Store.LIDs = mappedMember{}
	msg := &Message{ID: "first", Chat: groupJID, Sender: peerJID, Kind: "text", Text: "Lunch?"}
	reply := f.send(t, s, Request{Type: "send", Message: msg, Chat: groupJID, Text: "@155500002 yes! @1555000029", Mentions: []string{peerJID}})
	ci := f.sent.GetExtendedTextMessage().GetContextInfo()
	if reply.Text != "@7799 yes! @1555000029" || reply.MentionAliases["7799@lid"] != peerJID || reply.QuoteName != peerJID || ci.GetParticipant() != "7799@lid" ||
		len(ci.GetMentionedJID()) != 1 || ci.GetMentionedJID()[0] != "7799@lid" {
		t.Fatal(reply, ci)
	}
	f.send(t, s, Request{Type: "react", Message: msg, Chat: groupJID, Text: "🥳"})
	if f.sent.GetReactionMessage().GetKey().GetParticipant() != "7799@lid" {
		t.Fatal("reaction included resolved phone number")
	}
	r := Request{Type: "send", Chat: groupJID, Text: "@123", Mentions: []string{"123@s.whatsapp.net"}}
	if s.handle(t.Context(), r) == nil {
		t.Fatal("unresolved phone number sent to a hidden-ID group")
	}
}

func TestParsedHistoryEditsAndStatusRouting(t *testing.T) {
	s, _ := messagesForTest(t)
	peer, _ := parseJID(peerJID)
	now := uint64(time.Now().Unix())
	edit := &waWeb.WebMessageInfo{
		Key:              &waCommon.MessageKey{ID: new("edit-action"), FromMe: new(true)},
		Message:          s.client.BuildEdit(peer, "original", &waE2E.Message{Conversation: new("Edited on phone")}),
		MessageTimestamp: &now,
	}
	parsed, err := s.client.ParseWebMessage(peer, edit)
	if err != nil {
		t.Fatal(err)
	}
	m := s.convert(parsed, true).(*Message)
	if m.ID != "edit-action" || m.Kind != "edit" || m.Target != "original" || m.Text != "Edited on phone" {
		t.Fatal(m)
	}
	raw := &waWeb.WebMessageInfo{
		Key:              &waCommon.MessageKey{ID: new("status"), Participant: new(peerJID), FromMe: new(false)},
		Message:          &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: new("At the studio")}},
		MessageTimestamp: &now,
	}
	parsed, err = s.client.ParseWebMessage(types.StatusBroadcastJID, raw)
	if err != nil {
		t.Fatal(err)
	}
	post := s.convert(parsed, true).(*Message)
	if post.Chat != statusJID || post.Sender != peerJID || post.Expires != int64(now)+86400 {
		t.Fatal(post)
	}
	parsed.Info.Chat = types.NewJID("123", types.BroadcastServer)
	dm := s.convert(parsed, false).(*Message)
	if dm.Chat != peerJID || dm.Sender != peerJID || dm.Expires != 0 {
		t.Fatal(dm)
	}
}

func TestPhotoStatusDimensionsAndReply(t *testing.T) {
	s, f := messagesForTest(t)
	path := filepath.Join(t.TempDir(), "photo.png")
	img := image.NewRGBA(image.Rect(0, 0, 320, 180))
	var data bytes.Buffer
	if err := png.Encode(&data, img); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, data.Bytes(), 0600); err != nil {
		t.Fatal(err)
	}
	status := f.send(t, s, Request{Type: "send", Chat: statusJID, Kind: "image", Path: path, Text: "Morning"})
	photo := f.sent.GetImageMessage()
	if photo.GetWidth() != 320 || photo.GetHeight() != 180 || status.Expires != status.Time+86400 || !bytes.Equal(f.uploaded, data.Bytes()) {
		t.Fatal(status)
	}
	status.Mine, status.Sender = false, peerJID
	reply := f.send(t, s, Request{Type: "send", Chat: peerJID, Message: status, Text: "Hey!"})
	quote := f.sent.GetExtendedTextMessage().GetContextInfo().GetQuotedMessage().GetImageMessage()
	if reply.QuoteText != "Morning" || quote.GetWidth() != 320 || quote.GetDirectPath() != "/example" {
		t.Fatal(reply)
	}
}

func TestIncomingTimersAndHiddenFrames(t *testing.T) {
	s, f := messagesForTest(t)
	peer, _ := parseJID(peerJID)
	evt := &events.Message{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: peer, Sender: peer}, ID: "setting", Timestamp: time.Now()}}
	for _, msg := range []*waE2E.Message{
		{ProtocolMessage: &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_EPHEMERAL_SETTING.Enum(), EphemeralExpiration: new(uint32(86400)), EphemeralSettingTimestamp: new(int64(12))}},
		{ProtocolMessage: &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_HISTORY_SYNC_NOTIFICATION.Enum()}},
		{ProtocolMessage: &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_REVOKE.Enum()}},
		{SenderKeyDistributionMessage: &waE2E.SenderKeyDistributionMessage{}},
		{ReactionMessage: &waE2E.ReactionMessage{Text: new("👍")}},
	} {
		evt.Message = msg
		if s.convert(evt, false) != nil {
			t.Fatal("displayed a control message")
		}
	}
	sent := f.send(t, s, Request{Type: "send", Chat: peerJID, Text: "Hi"})
	if sent.Expires != sent.Time+86400 {
		t.Fatal(sent)
	}
	evt.IsEphemeral = true
	evt.Message = &waE2E.Message{Conversation: new("missing lifetime")}
	if s.convert(evt, false) != nil {
		t.Fatal("retained content with missing lifetime")
	}
	evt.SourceWebMsg = &waWeb.WebMessageInfo{EphemeralDuration: new(uint32(5))}
	evt.Info.Timestamp = time.Now().Add(-time.Minute)
	if s.convert(evt, true) != nil {
		t.Fatal("retained stale disappearing message")
	}
}

func TestMediaPreviewAndUnknownFilename(t *testing.T) {
	for mt, ext := range map[string]string{
		"image/heic": ".heic", "image/gif": ".gif", "image/png": ".png", "video/quicktime": ".mov",
		"audio/ogg; codecs=opus": ".ogg", "audio/mpeg": ".mp3", "audio/x-wav": ".wav", "audio/aac": ".aac",
		"text/plain; charset=utf-8": ".txt", "application/x-sh": ".bin", "../shell.command": ".bin",
	} {
		if cacheExtension(mt) != ext {
			t.Error(mt)
		}
	}
	doc := &waE2E.Message{DocumentMessage: &waE2E.DocumentMessage{FileName: new("../../minutes.pdf")}}
	if quotePreview(doc) != "minutes.pdf" {
		t.Fatal(quotePreview(doc))
	}
	if preview := quotePreview(&waE2E.Message{Conversation: new(strings.Repeat("🎹", 200))}); preview != strings.Repeat("🎹", 160)+"…" {
		t.Fatal(preview)
	}
	if quotePreview(&waE2E.Message{ImageMessage: &waE2E.ImageMessage{ViewOnce: new(true), Caption: new("private")}}) != "View once" {
		t.Fatal("view-once quote leaked")
	}
}

func TestBridgeMessageContractAndPreviews(t *testing.T) {
	// Swift Codable requires the keys even when the value is false or empty.
	data, err := json.Marshal(Message{})
	if err != nil {
		t.Fatal(err)
	}
	var values map[string]any
	if err = json.Unmarshal(data, &values); err != nil {
		t.Fatal(err)
	}
	for _, field := range []string{"id", "chat", "sender", "name", "mine", "time", "kind", "text"} {
		if _, ok := values[field]; !ok {
			t.Errorf("missing required field %s", field)
		}
	}
	for _, test := range []struct {
		wire          *waE2E.Message
		kind, preview string
	}{
		{&waE2E.Message{ContactMessage: &waE2E.ContactMessage{DisplayName: new("River")}}, "unsupported", "Contact · River"},
		{&waE2E.Message{LocationMessage: &waE2E.LocationMessage{Name: new("Lakeside")}}, "unsupported", "Location · Lakeside"},
		{&waE2E.Message{PollCreationMessageV3: &waE2E.PollCreationMessage{Name: new("Dinner?")}}, "unsupported", "Poll · Dinner?"},
		{&waE2E.Message{PtvMessage: &waE2E.VideoMessage{Caption: new("Circle")}}, "video", "Circle"},
		{&waE2E.Message{StickerMessage: &waE2E.StickerMessage{}}, "sticker", "sticker"},
		{&waE2E.Message{}, "unsupported", "Open on your phone"},
	} {
		kind, _, _, _ := describe(test.wire)
		if kind != test.kind || quotePreview(test.wire) != test.preview {
			t.Fatal(test)
		}
	}
}

func TestRefuseOversizedOrMalformedMedia(t *testing.T) {
	s, f := messagesForTest(t)
	path := filepath.Join(t.TempDir(), "empty")
	if err := os.WriteFile(path, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if s.handle(t.Context(), Request{Type: "send", Chat: peerJID, Path: path, Kind: "document"}) == nil {
		t.Fatal("empty file accepted")
	}
	pointer := mediaMetadata{DirectPath: "/example", Length: maxAttachmentSize + 1, Key: make([]byte, 32), SHA: make([]byte, 32), EncryptedSHA: make([]byte, 32)}
	data, _ := json.Marshal(pointer)
	for _, ref := range []string{"not JSON", "{}", string(data)} {
		m := &Message{ID: "media", Chat: peerJID, Sender: peerJID, Kind: "image", Ref: ref}
		if s.handle(t.Context(), Request{Type: "download", Chat: peerJID, Message: m}) == nil || len(f.out) > 0 {
			t.Fatal("accepted invalid pointer")
		}
	}
}
