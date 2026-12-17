package main

import (
	"testing"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waAdv"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestChatSettingCommands(t *testing.T) {
	var got event
	s := newOfflineSession(t, func(v any) { got = v.(event) })
	fake := &fakeAccount{}
	s.transport = fake
	send := func(r Request) *waSyncAction.SyncActionValue {
		t.Helper()
		r.Request = r.Type + "-cmd"
		if err := s.handle(t.Context(), r); err != nil {
			t.Fatal(err)
		}
		if got["type"] != "ack" || got["request"] != r.Request || got["chat"] != r.Chat {
			t.Fatalf("missing acknowledgement for %s", r.Type)
		}
		return fake.patch.Mutations[0].Value
	}
	for _, active := range []bool{true, false} {
		a := send(Request{Type: "archive", Chat: groupJID, Active: active, Time: 400}).GetArchiveChatAction()
		if a == nil || a.GetArchived() != active || a.GetMessageRange().GetLastMessageTimestamp() != 400 {
			t.Fatal("wrong archive range")
		}
		if active && (len(fake.patch.Mutations) != 2 || fake.patch.Mutations[1].Value.GetPinAction().GetPinned()) {
			t.Fatal("archive should unpin")
		}
		pin := send(Request{Type: "pin", Chat: groupJID, Active: active}).GetPinAction()
		if pin == nil || pin.GetPinned() != active {
			t.Fatal("wrong pin value")
		}
		mute := send(Request{Type: "mute", Chat: peerJID, Active: active}).GetMuteAction()
		if mute == nil || mute.GetMuted() != active || (active && mute.GetMuteEndTimestamp() != -1) {
			t.Fatal("wrong permanent mute")
		}
		read := send(Request{Type: "markRead", Chat: peerJID, Active: active, Time: 500}).GetMarkChatAsReadAction()
		if read == nil || read.GetRead() != active || read.GetMessageRange().GetLastMessageTimestamp() != 500 {
			t.Fatal("wrong mark-as-read range")
		}
		star := send(Request{Type: "star", Chat: peerJID, Active: active, Message: &Message{Chat: peerJID, ID: "first"}}).GetStarAction()
		if star == nil || star.GetStarred() != active || fake.patch.Mutations[0].Index[2] != "first" {
			t.Fatal("wrong star mutation")
		}
	}
	until := time.Now().Add(8 * time.Hour).Unix()
	mute := send(Request{Type: "mute", Chat: peerJID, Active: true, Time: until}).GetMuteAction()
	if mute.GetMuteEndTimestamp() != until*1000 {
		t.Fatal("wrong mute end")
	}
	for _, r := range []Request{
		{Type: "archive", Chat: statusJID},
		{Type: "mute", Chat: peerJID, Time: 1, Active: true},
		{Type: "markRead", Chat: peerJID},
		{Type: "star", Chat: peerJID, Message: &Message{ID: "m", Chat: groupJID}},
		{Type: "star", Chat: peerJID, Message: &Message{ID: "m", Chat: peerJID, Expires: 1}},
	} {
		if s.handle(t.Context(), r) == nil {
			t.Fatalf("invalid %s accepted", r.Type)
		}
	}
}

func TestSettingsHistoryAndLiveEvents(t *testing.T) {
	var got event
	var setting chatSetting
	var starred bool
	s := newOfflineSession(t, func(v any) {
		got = v.(event)
		switch got["type"] {
		case "settings":
			setting = got["settings"].([]chatSetting)[0]
		case "messages":
			starred = got["messages"].([]any)[0].(*Message).Starred
		}
	})
	h := syncFixture(1)
	c := h.Conversations[0]
	c.Archived, c.MarkedAsUnread, c.Pinned, c.MuteEndTime = new(true), new(true), new(uint32(0)), new(uint64(1800000000000))
	c.Messages[0].Message.Starred = new(true)
	s.history(h)
	if !starred || setting.Chat != c.GetPnJID() || !*setting.Archived || *setting.Pinned || !*setting.MarkedUnread || *setting.MutedUntil != 1800000000 {
		t.Fatal("missing history metadata")
	}
	jid, _ := parseJID(peerJID)
	s.handleEvent(&events.UnarchiveChatsSetting{Action: &waSyncAction.UnarchiveChatsSetting{UnarchiveChats: new(true)}})
	if got["type"] != "autoUnarchive" || got["active"] != true {
		t.Fatal("auto-unarchive preference lost")
	}
	s.handleEvent(&events.Archive{JID: jid, Action: &waSyncAction.ArchiveChatAction{Archived: new(false)}})
	if *setting.Archived || setting.Pinned != nil || setting.MutedUntil != nil {
		t.Fatal("unarchive should leave other settings intact")
	}
	s.handleEvent(&events.Mute{JID: jid, Action: &waSyncAction.MuteAction{Muted: new(true), MuteEndTimestamp: new(int64(-1))}})
	if *setting.MutedUntil != -1 {
		t.Fatal("permanent mute lost")
	}
	s.handleEvent(&events.Pin{JID: jid, Action: &waSyncAction.PinAction{Pinned: new(true)}})
	if !*setting.Pinned {
		t.Fatal("pin lost")
	}
	s.handleEvent(&events.Star{ChatJID: jid, MessageID: "m", Action: &waSyncAction.StarAction{Starred: new(false)}})
	if got["type"] != "star" || got["active"] != false || got["id"] != "m" {
		t.Fatal("unstar lost")
	}
	for _, through := range []int64{0, 100, 300} {
		action := &waSyncAction.MarkChatAsReadAction{Read: new(true), MessageRange: &waSyncAction.SyncActionMessageRange{LastMessageTimestamp: &through}}
		s.handleEvent(&events.MarkChatAsRead{JID: jid, Timestamp: time.Unix(200, 0), Action: action})
		if through == 0 {
			through = 200
		}
		if got["type"] != "markRead" || got["active"] != true || got["time"] != min(through, int64(200)) {
			t.Fatal("wrong read-through timestamp")
		}
	}
}

func TestPairedDeviceSettingsSnapshot(t *testing.T) {
	var got []chatSetting
	s := newOfflineSession(t, func(v any) { got = v.(event)["settings"].([]chatSetting) })
	device := s.client.Store
	device.ID = new(types.NewADJID("1", 0, 3))
	device.Account = &waAdv.ADVSignedDeviceIdentity{
		Details: []byte{1}, AccountSignature: make([]byte, 64), AccountSignatureKey: make([]byte, 32), DeviceSignature: make([]byte, 64),
	}
	if err := device.Save(t.Context()); err != nil {
		t.Fatal(err)
	}
	jid, _ := parseJID(peerJID)
	if err := device.ChatSettings.PutMutedUntil(t.Context(), jid, store.MutedForever); err != nil {
		t.Fatal(err)
	}
	s.cachedSettings()
	if len(got) != 1 || got[0].Chat != peerJID || got[0].Archived != nil || *got[0].MutedUntil != -1 {
		t.Fatal("mute-only snapshot should preserve archive")
	}
	if err := device.ChatSettings.PutArchived(t.Context(), jid, true); err != nil {
		t.Fatal(err)
	}
	s.handleEvent(&events.AppStateSyncComplete{Name: appstate.WAPatchRegularLow})
	if len(got) != 1 || !*got[0].Archived {
		t.Fatal("archive snapshot missing")
	}
}
