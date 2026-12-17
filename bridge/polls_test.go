package main

import (
	"bytes"
	"context"
	"encoding/json"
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

type testPollStore struct {
	store.MsgSecretStore
	key []byte
}

func (f testPollStore) GetMessageSecret(_ context.Context, _, sender types.JID, _ types.MessageID) ([]byte, types.JID, error) {
	return f.key, sender, nil
}

func TestPollRoundTrip(t *testing.T) {
	s, f := messagesForTest(t)
	s.setTimer(groupJID, 86400, 1)
	options := []string{"One", "Two"}
	poll := f.send(t, s, Request{Type: "poll", Chat: groupJID, Text: "Choose", Options: options})
	if poll.Poll == nil || poll.Poll.Limit != 1 || poll.Expires != poll.Time+86400 || poll.Kind != "poll" || poll.Text != "Choose" {
		t.Fatal(poll)
	}
	key := f.sent.GetMessageContextInfo().GetMessageSecret()
	if len(key) != 32 {
		t.Fatal("missing secret")
	}
	encoded, _ := json.Marshal(poll)
	secret, _ := json.Marshal(key)
	if bytes.Contains(encoded, secret) {
		t.Fatal("poll secret leaked")
	}
	request := Request{Type: "vote", Chat: groupJID, Message: poll, Options: options[:1]}
	if err := s.handle(t.Context(), request); err == nil {
		t.Fatal("voted without secret")
	}
	s.client.Store.MsgSecrets = testPollStore{key: key}
	for _, bad := range []Request{
		{Type: "poll", Chat: statusJID, Text: "Q", Options: options},
		{Type: "poll", Chat: groupJID, Text: "Q", Options: []string{"A", "A"}},
		{Type: "poll", Chat: groupJID, Text: "Q", Options: options[:1]},
		{Type: "vote", Chat: groupJID, Message: poll, Options: options},
		{Type: "vote", Chat: groupJID, Message: poll, Options: []string{"Unknown"}},
		{Type: "vote", Chat: peerJID, Message: poll, Options: options[:1]},
	} {
		if s.handle(t.Context(), bad) == nil {
			t.Fatal("invalid poll command accepted")
		}
	}
	vote := f.send(t, s, request)
	if vote.Target != poll.ID || vote.Kind != "vote" || vote.Vote == nil || len(vote.Vote.Choices) != 1 {
		t.Fatal(vote)
	}
	group, _ := parseJID(groupJID)
	me, _ := parseJID(meJID)
	evt := &events.Message{Message: f.sent, Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: group, Sender: me, IsGroup: true, IsFromMe: true}, ID: "vote", Timestamp: time.Now()}}
	decoded := s.convert(evt, false).(*Message)
	if decoded.Target != poll.ID || !bytes.Equal(decoded.Vote.Choices[0], whatsmeow.HashPollOptions(options)[0]) {
		t.Fatal("vote mismatch")
	}
	request.Options = []string{}
	retracted := f.send(t, s, request)
	if retracted.Vote.Choices == nil || len(retracted.Vote.Choices) != 0 {
		t.Fatal("expected an empty ballot")
	}
}

func TestPollHistory(t *testing.T) {
	s, _ := messagesForTest(t)
	options := []string{"Lunch", "Dinner"}
	p := s.client.BuildPollCreation("When?", options, 0).PollCreationMessage
	group, _ := parseJID(groupJID)
	me, _ := parseJID(meJID)
	update := &waWeb.PollUpdate{PollUpdateMessageKey: &waCommon.MessageKey{Participant: new(peerJID)}, SenderTimestampMS: new(int64(8000)),
		Vote: &waE2E.PollVoteMessage{SelectedOptions: whatsmeow.HashPollOptions(options)}}
	evt := &events.Message{Message: &waE2E.Message{PollCreationMessageV3: p},
		SourceWebMsg: &waWeb.WebMessageInfo{PollUpdates: []*waWeb.PollUpdate{update}},
		Info:         types.MessageInfo{MessageSource: types.MessageSource{Chat: group, Sender: me, IsGroup: true, IsFromMe: true}, ID: "poll", Timestamp: time.Now()}}
	poll := s.convert(evt, true).(*Message)
	if poll.Poll == nil || len(poll.Poll.Votes[peerJID].Choices) != 2 {
		t.Fatal("missing historical votes")
	}
	p.HideParticipantName = new(true)
	hidden := s.convert(evt, true).(*Message)
	if hidden.Poll != nil || hidden.Kind != "unsupported" {
		t.Fatal("exposed hidden poll")
	}
}
