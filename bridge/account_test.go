package main

import (
	"context"
	"slices"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type fakeAccount struct {
	patch        appstate.PatchInfo
	timer        time.Duration
	group        *types.GroupInfo
	reads        []string
	chat, sender types.JID
	typing       types.ChatPresence
	presence     types.Presence
	rejected     string
}

func (f *fakeAccount) IsLoggedIn() bool { return true }

func (f *fakeAccount) SendAppState(_ context.Context, patch appstate.PatchInfo) error {
	f.patch = patch
	return nil
}

func (f *fakeAccount) GetJoinedGroups(context.Context) ([]*types.GroupInfo, error) {
	return []*types.GroupInfo{f.group}, nil
}

func (f *fakeAccount) GetGroupInfo(_ context.Context, jid types.JID) (*types.GroupInfo, error) {
	if jid != f.group.JID {
		return nil, whatsmeow.ErrNotLoggedIn
	}
	return f.group, nil
}

func (f *fakeAccount) CreateGroup(_ context.Context, r whatsmeow.ReqCreateGroup) (*types.GroupInfo, error) {
	jid, _ := parseJID(groupJID)
	f.group = &types.GroupInfo{JID: jid, GroupName: types.GroupName{Name: r.Name}, AddressingMode: types.AddressingModePN}
	for _, p := range r.Participants {
		f.group.Participants = append(f.group.Participants, types.GroupParticipant{JID: p})
	}
	return f.group, nil
}

func (f *fakeAccount) GetProfilePictureInfo(context.Context, types.JID, *whatsmeow.GetProfilePictureParams) (*types.ProfilePictureInfo, error) {
	return nil, whatsmeow.ErrProfilePictureUnauthorized
}

func (f *fakeAccount) MarkRead(_ context.Context, ids []string, _ time.Time, chat, sender types.JID, _ ...types.ReceiptType) error {
	f.reads, f.chat, f.sender = ids, chat, sender
	return nil
}

func (f *fakeAccount) SendChatPresence(_ context.Context, chat types.JID, state types.ChatPresence, _ types.ChatPresenceMedia) error {
	f.chat, f.typing = chat, state
	return nil
}

func (f *fakeAccount) SendPresence(_ context.Context, state types.Presence) error {
	f.presence = state
	return nil
}

func (f *fakeAccount) RejectCall(_ context.Context, from types.JID, id string) error {
	f.sender, f.rejected = from, id
	return nil
}

func TestAccountCommands(t *testing.T) {
	var got []event
	s := newOfflineSession(t, func(v any) { got = append(got, v.(event)) })
	create := Request{Type: "createGroup", Text: "Friends", Members: []string{peerJID}, Request: "command"}
	if s.handle(t.Context(), create) == nil {
		t.Fatal("unpaired group creation")
	}
	fake := &fakeAccount{}
	s.transport = fake
	run := func(r Request) {
		t.Helper()
		if err := s.handle(t.Context(), r); err != nil {
			t.Fatalf("%s failed: %v", r.Type, err)
		}
	}
	run(create)
	if len(got) != 2 || got[0]["type"] != "contacts" || got[1]["type"] != "ack" || got[1]["request"] != "command" || got[1]["chat"] != groupJID {
		t.Fatal(got)
	}
	run(Request{Type: "members", Chat: groupJID})
	s.joinedGroups()
	for _, e := range got[2:] {
		g := e["contacts"].([]contact)[0]
		if g.ID != groupJID || !slices.Equal(g.Members, []string{peerJID}) || g.Name != "Friends" {
			t.Fatal(g)
		}
	}
	read := Request{Type: "read", Chat: groupJID, IDs: []string{"m1", "m2"}}
	if s.handle(t.Context(), read) == nil {
		t.Fatal("missing participant accepted")
	}
	read.Sender = peerJID
	run(read)
	if fake.chat.String() != groupJID || fake.sender.String() != peerJID || !slices.Equal(fake.reads, read.IDs) {
		t.Fatal("wrong grouped receipt")
	}
	read.Chat = peerJID
	run(read)
	if !fake.sender.IsEmpty() || fake.chat.String() != peerJID {
		t.Fatal("wrong direct receipt")
	}
	run(Request{Type: "typing", Chat: groupJID, Active: true})
	if fake.chat.String() != groupJID || fake.typing != types.ChatPresenceComposing {
		t.Fatal("typing not signalled")
	}
	run(Request{Type: "typing", Chat: groupJID})
	if fake.typing != types.ChatPresencePaused {
		t.Fatal("typing not paused")
	}
	s.active.Store(true)
	run(Request{Type: "presence"})
	if fake.presence != types.PresenceAvailable {
		t.Fatal("unexpected foreground presence")
	}
	s.active.Store(false)
	run(Request{Type: "presence"})
	if fake.presence != types.PresenceUnavailable {
		t.Fatal("unexpected background presence")
	}
	run(Request{Type: "avatar", Chat: peerJID})
	if got[len(got)-1]["path"] != "" {
		t.Fatal("private profile picture emitted")
	}
	from := types.NewADJID("123", 0, 2)
	s.handleEvent(&events.CallOffer{BasicCallMeta: types.BasicCallMeta{CallID: "c1", CallCreator: from, Timestamp: time.Now()}})
	run(Request{Type: "rejectCall", ID: "c1", Sender: from.ToNonAD().String()})
	if fake.sender != from || fake.rejected != "c1" || got[len(got)-1]["state"] != "reject" {
		t.Fatal("wrong call rejection")
	}
}

func (f *fakeAccount) UpdateGroupParticipants(_ context.Context, jid types.JID, members []types.JID, action whatsmeow.ParticipantChange) ([]types.GroupParticipant, error) {
	if jid != f.group.JID || len(members) != 1 {
		return nil, whatsmeow.ErrNotLoggedIn
	}
	person := members[0]
	if person.User == "403" {
		return []types.GroupParticipant{{JID: person, Error: 403}}, nil
	}
	list := f.group.Participants
	i := slices.IndexFunc(list, func(p types.GroupParticipant) bool { return p.JID == person })
	if i < 0 && action != whatsmeow.ParticipantChangeAdd {
		return nil, whatsmeow.ErrNotLoggedIn
	}
	switch action {
	case whatsmeow.ParticipantChangeAdd:
		f.group.Participants = append(list, types.GroupParticipant{JID: person})
	case whatsmeow.ParticipantChangeRemove:
		f.group.Participants = slices.Delete(list, i, i+1)
	case whatsmeow.ParticipantChangePromote:
		list[i].IsAdmin = true
	case whatsmeow.ParticipantChangeDemote:
		list[i].IsAdmin = false
	default:
		return nil, whatsmeow.ErrNotLoggedIn
	}
	return []types.GroupParticipant{{JID: person}}, nil
}

func (f *fakeAccount) SetGroupName(_ context.Context, jid types.JID, name string) error {
	if jid != f.group.JID {
		return whatsmeow.ErrNotLoggedIn
	}
	f.group.Name = name
	return nil
}

func (f *fakeAccount) LeaveGroup(_ context.Context, jid types.JID) error {
	if jid != f.group.JID {
		return whatsmeow.ErrNotLoggedIn
	}
	f.group = nil
	return nil
}

func TestGroupActions(t *testing.T) {
	var got []event
	s := newOfflineSession(t, func(v any) { got = append(got, v.(event)) })
	me, _ := parseJID(meJID)
	s.client.Store.ID = &me
	jid, _ := parseJID(groupJID)
	s.client.Store.LID = types.NewJID("789", types.HiddenUserServer)
	fake := &fakeAccount{group: &types.GroupInfo{JID: jid, Participants: []types.GroupParticipant{{JID: s.client.Store.LID, IsSuperAdmin: true}}}}
	s.transport = fake
	run := func(kind string, members ...string) contact {
		t.Helper()
		got = nil
		req := Request{Type: "groupAction", Kind: kind, Chat: groupJID, Members: members, Text: " Picnic ", Request: "action"}
		if err := s.handle(t.Context(), req); err != nil {
			t.Fatalf("%s failed: %v", kind, err)
		}
		if len(got) != 2 || got[0]["type"] != "ack" || got[0]["request"] != "action" || got[1]["type"] != "contacts" {
			t.Fatal(got)
		}
		return got[1]["contacts"].([]contact)[0]
	}
	g := run("add", peerJID)
	if !slices.Equal(g.Members, []string{meJID, peerJID}) || !slices.Equal(g.Admins, []string{meJID}) {
		t.Fatal(g)
	}
	// The local phone number maps to a different participant ID on the server.
	p := &fake.group.Participants[1]
	p.PhoneNumber = p.JID
	p.JID = types.NewJID("456", types.HiddenUserServer)
	if g = run("promote", peerJID); !slices.Equal(g.Admins, []string{meJID, peerJID}) {
		t.Fatal(g)
	}
	if g = run("demote", peerJID); !slices.Equal(g.Admins, []string{meJID}) {
		t.Fatal(g)
	}
	if g = run("rename"); g.Name != "Picnic" {
		t.Fatal(g)
	}
	if g = run("remove", peerJID); !slices.Equal(g.Members, []string{meJID}) {
		t.Fatal(g)
	}
	got = nil
	for _, r := range []Request{
		{Kind: "rename", Chat: groupJID, Text: "   "},
		{Kind: "leave", Chat: peerJID},
		{Kind: "remove", Chat: groupJID, Members: []string{meJID}},
		{Kind: "remove", Chat: groupJID, Members: []string{peerJID}},
		{Kind: "add", Chat: groupJID, Members: []string{peerJID, peerJID}},
		{Kind: "add", Chat: groupJID, Members: []string{"403@lid"}},
		{Kind: "add", Chat: groupJID, Members: []string{statusJID}},
	} {
		r.Type = "groupAction"
		if err := s.handle(t.Context(), r); err == nil || len(got) > 0 {
			t.Fatalf("invalid group action accepted: %+v", r)
		}
	}
	g = run("leave")
	if fake.group != nil || g.Members == nil || g.Admins == nil || len(g.Members)+len(g.Admins) > 0 {
		t.Fatal(g)
	}
}

func (f *fakeAccount) SetDisappearingTimer(_ context.Context, chat types.JID, d time.Duration, at time.Time) error {
	if chat.User == "403" || at.IsZero() {
		return whatsmeow.ErrNotLoggedIn
	}
	f.chat, f.timer = chat, d
	return nil
}

func TestChangeDisappearingTimer(t *testing.T) {
	var got []event
	s := newOfflineSession(t, func(v any) { got = append(got, v.(event)) })
	account := &fakeAccount{}
	s.transport = account
	for _, r := range []Request{
		{Chat: statusJID, Timer: new(uint32(86400))},
		{Chat: peerJID},
		{Chat: groupJID, Timer: new(uint32(120))},
		{Chat: "403@lid", Timer: new(uint32(86400))},
	} {
		r.Type = "timer"
		if s.handle(t.Context(), r) == nil || !account.chat.IsEmpty() || len(got) > 0 {
			t.Fatalf("changed timer for invalid request: %+v", r)
		}
	}
	for _, chat := range []string{peerJID, groupJID} {
		for _, seconds := range []uint32{86400, 604800, 7776000, 0} {
			got = nil
			if err := s.handle(t.Context(), Request{Type: "timer", Chat: chat, Timer: &seconds, Request: "cmd"}); err != nil {
				t.Fatal(err)
			}
			if account.chat.String() != chat || account.timer != time.Duration(seconds)*time.Second {
				t.Fatal("sent the wrong chat timer")
			}
			if len(got) != 2 || got[0]["type"] != "timers" || got[0]["timers"].(map[string]uint32)[chat] != seconds ||
				got[1]["type"] != "ack" || got[1]["request"] != "cmd" {
				t.Fatal(got)
			}
			if s.messages.context(chat).GetExpiration() != seconds {
				t.Fatal("wrong outgoing expiration")
			}
			restarted, err := newMessageService(s.client, s.dir, s.emit)
			if err != nil {
				t.Fatal(err)
			}
			restarted.emitTimers()
			if got[2]["history"] != true || got[2]["timers"].(map[string]uint32)[chat] != seconds {
				t.Fatal("wrong timer after restart")
			}
		}
	}
}
