package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestCommandsRecoverAfterInvalidLine(t *testing.T) {
	input := strings.NewReader("private malformed data\n" + `{"type":"send","chat":"1@g.us","text":"😊\nwith a newline","mentions":["123@lid"],"message":{"id":"a","mine":true}}`)
	var out bytes.Buffer
	commands := requests(t.Context(), input, writer(&out, func() { t.Error("write") }))
	got := <-commands
	if got.Type != "send" || got.Chat != "1@g.us" || got.Text != "😊\nwith a newline" || !got.Message.Mine || !slices.Equal(got.Mentions, []string{"123@lid"}) {
		t.Errorf("wrong command %+v", got)
	}
	if _, ok := <-commands; ok {
		t.Fatal("extra command")
	}
	var e event
	if json.Unmarshal(out.Bytes(), &e) != nil || e["type"] != "error" || strings.Contains(out.String(), "private") {
		t.Fatalf("unexpected error output %s", out.String())
	}
}

func TestConcurrentWritesOneJSONLinePerEvent(t *testing.T) {
	var out bytes.Buffer
	emit := writer(&out, func() { t.Error("write") })
	var wg sync.WaitGroup
	for i := range 64 {
		wg.Go(func() { emit(event{"id": i, "text": "a\nb"}) })
	}
	wg.Wait()
	lines := bytes.Split(bytes.TrimSpace(out.Bytes()), []byte("\n"))
	if len(lines) != 64 {
		t.Fatalf("got %d lines", len(lines))
	}
	for _, line := range lines {
		if !json.Valid(line) {
			t.Fatalf("invalid JSON: %q", line)
		}
	}
}

func TestAddressesAndGroups(t *testing.T) {
	for _, id := range []string{"123@s.whatsapp.net", "42@lid", "124-567@g.us", "12@g.us", "status@broadcast"} {
		if jid, err := parseJID(id); err != nil || jid.String() != id {
			t.Errorf("rejected %s", id)
		}
	}
	for _, id := range []string{"123", "@s.whatsapp.net", "123:2@s.whatsapp.net", "12@newsletter", "12@broadcast", "12@lid@abc", "12-3@s.whatsapp.net", "../@g.us"} {
		if _, err := parseJID(id); err == nil {
			t.Errorf("accepted %s", id)
		}
	}
	self := types.NewADJID("1", 0, 3)
	r := Request{Text: "   Picnic ", Members: []string{"1@s.whatsapp.net", "2@lid", "2@lid", "3@s.whatsapp.net"}}
	g, err := groupRequest(r, self)
	if err != nil || g.Name != "Picnic" || len(g.Participants) != 2 || g.Participants[0].User != "2" {
		t.Fatalf("bad group %v %v", g, err)
	}
	for _, bad := range []Request{{Members: r.Members}, {Text: "a"}, {Text: "a", Members: []string{"1@s.whatsapp.net"}}, {Text: "a", Members: []string{"11@g.us"}}} {
		if _, err := groupRequest(bad, self); err == nil {
			t.Errorf("accepted %+v", bad)
		}
	}
}

// Create a real, unpaired SQLite store. Only TestQRHandshake connects, and
// that test requires explicit opt-in.
func newOfflineSession(t testing.TB, emit func(any)) *session {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "Data #1 ?")
	if err := privateDir(dir); err != nil {
		t.Fatal(err)
	}
	s, err := openSession(t.Context(), dir, emit)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.close)
	return s
}

func TestDeviceDataLifecycle(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "WhatsAppDevice")
	if err := privateDir(dir); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(dir)
	if err != nil || info.Mode().Perm() != 0700 {
		t.Fatal("not private")
	}
	s, err := openSession(t.Context(), dir, func(any) {})
	if err != nil {
		t.Fatal(err)
	}
	if s.client.Store.ID != nil {
		t.Fatal("fresh device already linked")
	}
	s.handleEvent(&events.LoggedOut{})
	select {
	case <-s.loggedOut:
	default:
		t.Error("unlink not reported")
	}
	s.close()
	keep := filepath.Join(dir, "other")
	for _, name := range []string{keep, filepath.Join(dir, "Media", "photo"), filepath.Join(dir, "timers.json")} {
		if err := os.WriteFile(name, []byte("dummy"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := clearDevice(dir); err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 || entries[0].Name() != "other" {
		t.Errorf("wrong content after logout %v %v", entries, err)
	}
}

func TestContactsAndAvatars(t *testing.T) {
	var got []event
	s := newOfflineSession(t, func(v any) { got = append(got, v.(event)) })
	phone := types.NewJID("123", types.DefaultUserServer)
	group := types.NewJID("1234", types.GroupServer)
	people := s.people(map[types.JID]types.ContactInfo{
		phone: {FullName: "Friend", PushName: "Stranger"}, group: {FullName: "Not a person"},
	})
	if len(people) != 1 || people[0].Name != "Friend" || people[0].Group {
		t.Fatalf("%+v", people)
	}
	s.handleEvent(&events.JoinedGroup{GroupInfo: types.GroupInfo{
		JID: group, GroupName: types.GroupName{Name: "Picnic"}, Participants: []types.GroupParticipant{
			{PhoneNumber: phone, JID: types.NewJID("33", types.HiddenUserServer)}, {JID: phone, Error: 403},
		},
	}})
	g := got[0]["contacts"].([]contact)[0]
	if !g.Group || g.Name != "Picnic" || !slices.Equal(g.Members, []string{phone.String()}) {
		t.Fatal(g)
	}
	path := s.avatarPath(phone.String())
	if err := privateDir(filepath.Dir(path)); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("thumbnail"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := s.handle(t.Context(), Request{Type: "avatar", Chat: phone.String()}); err != nil || got[1]["path"] != path {
		t.Fatal("avatar cache miss", err)
	}
	s.handleEvent(&events.Picture{JID: phone, Remove: true})
	if _, err := os.Stat(path); !os.IsNotExist(err) || got[2]["path"] != "" {
		t.Fatal("did not invalidate avatar")
	}
}

func TestLiveMessagesReceiptsAndTyping(t *testing.T) {
	var got []event
	s := newOfflineSession(t, func(v any) { got = append(got, v.(event)) })
	phone := types.NewJID("123", types.DefaultUserServer)
	source := types.MessageSource{Chat: phone, Sender: types.NewADJID("123", 0, 5)}
	s.handleEvent(&events.Message{Info: types.MessageInfo{MessageSource: source, ID: "m1", Timestamp: time.Now()}, Message: &waE2E.Message{Conversation: new("Hey")}})
	s.handleEvent(&events.ChatPresence{MessageSource: source, State: types.ChatPresenceComposing})
	for _, typ := range []types.ReceiptType{types.ReceiptTypeDelivered, types.ReceiptTypeRead, types.ReceiptTypeRetry, types.ReceiptTypeSender} {
		s.handleEvent(&events.Receipt{MessageSource: source, Type: typ, MessageIDs: []string{"m1"}})
	}
	if len(got) != 4 || got[0]["history"] != false || got[0]["messages"].([]any)[0].(*Message).Text != "Hey" || got[1]["sender"] != phone.String() || got[1]["active"] != true || got[2]["state"] != "delivered" || got[3]["state"] != "read" {
		t.Fatalf("unexpected events %+v", got)
	}
}

func syncFixture(n int) *waHistorySync.HistorySync {
	c := &waHistorySync.Conversation{ID: new("77@lid"), PnJID: new("123@s.whatsapp.net"), EphemeralExpiration: new(uint32(86400))}
	for i := n; i > 0; i-- {
		m := &waWeb.WebMessageInfo{
			Key: &waCommon.MessageKey{ID: new(fmt.Sprint(i))}, MessageTimestamp: new(uint64(i)),
			Message: &waE2E.Message{Conversation: new("Fictional message")},
		}
		c.Messages = append(c.Messages, &waHistorySync.HistorySyncMsg{Message: m})
	}
	return &waHistorySync.HistorySync{Conversations: []*waHistorySync.Conversation{c}}
}

func TestHistoryOrderingAndBatching(t *testing.T) {
	var seen, batches int
	var timer uint32
	s := newOfflineSession(t, func(v any) {
		e := v.(event)
		if e["type"] == "timers" {
			timer = e["timers"].(map[string]uint32)["123@s.whatsapp.net"]
			return
		}
		rows := e["messages"].([]any)
		if e["history"] != true || len(rows) > historyBatch {
			t.Fatal("wrong sync batch")
		}
		batches++
		for _, raw := range rows {
			m := raw.(*Message)
			seen++
			if m.ID != fmt.Sprint(seen) || m.Chat != "123@s.whatsapp.net" {
				t.Fatalf("unexpected message %+v", m)
			}
		}
	})
	s.handleEvent(&events.HistorySync{Data: syncFixture(historyBatch + 1)})
	if seen != historyBatch+1 || batches != 2 {
		t.Fatalf("%d rows in %d batches", seen, batches)
	}
	if timer != 86400 || s.messages.context("123@s.whatsapp.net").GetExpiration() != timer {
		t.Error("missing timer")
	}
}

func TestCallEventsAndStaleDecline(t *testing.T) {
	var got []event
	s := newOfflineSession(t, func(v any) { got = append(got, v.(event)) })
	caller := types.NewADJID("123", 0, 2)
	meta := types.BasicCallMeta{CallID: "demo", CallCreator: caller, Timestamp: time.Now()}
	s.handleEvent(&events.CallOffer{BasicCallMeta: meta, Data: &waBinary.Node{Content: []waBinary.Node{{Tag: "video"}}}})
	if err := s.rejectCall(t.Context(), Request{ID: "demo", Sender: "456@s.whatsapp.net"}); err == nil {
		t.Fatal("wrong caller accepted")
	}
	s.handleEvent(&events.CallTerminate{BasicCallMeta: meta, Reason: "timeout"})
	if err := s.rejectCall(t.Context(), Request{ID: "demo", Sender: caller.ToNonAD().String()}); err == nil {
		t.Fatal("stale reject accepted")
	}
	s.callLog(&waSyncAction.CallLogRecord{
		CallID: new("prior"), CallCreatorJID: new("456@s.whatsapp.net"), IsIncoming: new(false),
		Participants: []*waSyncAction.CallLogRecord_ParticipantInfo{{UserJID: new("123@s.whatsapp.net")}},
		StartTime:    new(int64(1700000000000)), CallResult: waSyncAction.CallLogRecord_REJECTED.Enum(),
	})
	if len(got) != 3 || got[0]["video"] != true || got[0]["sender"] != "123@s.whatsapp.net" || got[1]["state"] != "missed" ||
		got[2]["history"] != true || got[2]["mine"] != true || got[2]["chat"] != "123@s.whatsapp.net" || got[2]["time"] != int64(1700000000) {
		t.Fatal(got)
	}
}

func TestQRHandshake(t *testing.T) {
	if os.Getenv("WA_TEST_QR") != "1" {
		t.Skip("set WA_TEST_QR=1 to connect without pairing")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 40*time.Second)
	defer cancel()
	reader, commands := io.Pipe()
	defer commands.Close()
	defer reader.Close()
	qr := make(chan bool, 2)
	done := make(chan error, 1)
	root := t.TempDir()
	go func() {
		done <- run(ctx, root, reader, func(v any) {
			e := v.(event)
			if e["state"] == "qr" {
				qr <- len(e["text"].(string)) > 80
			}
		})
	}()
	for i := range 2 {
		select {
		case <-ctx.Done():
			t.Fatal("no QR received")
		case err := <-done:
			t.Fatalf("unexpected exit: %v", err)
		case valid := <-qr:
			if !valid {
				t.Fatal("empty QR")
			}
			if i == 0 {
				if _, err := fmt.Fprintln(commands, `{"type":"reconnect"}`); err != nil {
					t.Fatal(err)
				}
			}
		}
	}
	commands.Close()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-ctx.Done():
		t.Fatal("did not stop after EOF")
	}
}

func BenchmarkHistory1000(b *testing.B) {
	s := newOfflineSession(b, writer(io.Discard, func() {}))
	fixture := syncFixture(1000)
	b.ReportAllocs()
	for b.Loop() {
		s.history(fixture)
	}
}

func TestHistoryUnreadCountsOnlyIncomingMessages(t *testing.T) {
	var rows []*Message
	s := newOfflineSession(t, func(v any) {
		batch, _ := v.(event)["messages"].([]any)
		for _, raw := range batch {
			rows = append(rows, raw.(*Message))
		}
	})
	me, _ := parseJID(meJID)
	s.client.Store.ID = &me
	h := syncFixture(70)
	c := h.Conversations[0]
	c.UnreadCount = new(uint32(3))
	c.Messages[0].Message.Key.FromMe = new(true)
	c.Messages[1].Message.Message = nil
	c.Messages[3].Message.Message = &waE2E.Message{ReactionMessage: &waE2E.ReactionMessage{Key: &waCommon.MessageKey{ID: new("1")}, Text: new("👍")}}
	s.history(h)
	var unread []string
	var prev int64
	for _, m := range rows {
		if m.Time < prev {
			t.Fatal("unread suffix reordered")
		}
		prev = m.Time
		if m.Unread {
			unread = append(unread, m.ID)
		}
	}
	if len(rows) != 69 || !slices.Equal(unread, []string{"65", "66", "68"}) {
		t.Fatalf("wrong unread IDs %v (%d rows)", unread, len(rows))
	}
}

func TestGroupRosterClearIsDistinctFromMissingFields(t *testing.T) {
	for _, g := range []contact{{ID: groupJID, Group: true}, {ID: groupJID, Group: true, Members: []string{}, Admins: []string{}}} {
		data, err := json.Marshal(g)
		if err != nil {
			t.Fatal(err)
		}
		if bytes.Contains(data, []byte(`"members":[]`)) != (g.Members != nil) || bytes.Contains(data, []byte(`"admins":[]`)) != (g.Admins != nil) {
			t.Fatalf("roster wire format: %s", data)
		}
	}
}
