package main

import (
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"testing"
	"time"
)

func TestCards(t *testing.T) {
	x := &waE2E.ExtendedTextMessage{Text: new("Go to https://example.org/a"), MatchedText: new("https://example.org/a"), Title: new("Example")}
	m := &waE2E.Message{ExtendedTextMessage: x}
	if c := messageCard(m); c == nil || c.Detail != "example.org" {
		t.Fatal(c)
	}
	for _, link := range []string{"https://hidden.example", "file:///tmp/other", "https://user@a.test"} {
		x.MatchedText = &link
		if messageCard(m) != nil {
			t.Fatal("hidden link")
		}
	}
	contact := &waE2E.Message{ContactMessage: &waE2E.ContactMessage{Vcard: new("BEGIN:VCARD\r\nitem1.TEL;waid=155500001:+1 55500001\r\nEND:VCARD")}}
	if c := messageCard(contact); c == nil || c.Phone != "155500001" {
		t.Fatal(c)
	}
	loc := &waE2E.Message{LocationMessage: &waE2E.LocationMessage{DegreesLatitude: new(44.0), DegreesLongitude: new(-4.0)}}
	if c := messageCard(loc); c == nil || c.URL != "https://maps.apple.com/?ll=44.000000,-4.000000" {
		t.Fatal(c)
	}
	loc.LocationMessage.DegreesLatitude = new(91.0)
	if messageCard(loc) != nil {
		t.Fatal("invalid coordinates")
	}
}

func TestAlbumChildrenAndForwardingScore(t *testing.T) {
	s, f := messagesForTest(t)
	peer, _ := types.ParseJID(peerJID)
	photo := &waE2E.ImageMessage{Caption: new("Studio")}
	msg := &waE2E.Message{AssociatedChildMessage: &waE2E.FutureProofMessage{Message: &waE2E.Message{ImageMessage: photo}}}
	e := &events.Message{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: peer, Sender: peer}, ID: "photo", Timestamp: time.Now()}, Message: msg}
	if m := s.convert(e, true).(*Message); m.Kind != "image" || m.Text != "Studio" {
		t.Fatal(m)
	}
	photo.ViewOnce = new(true)
	if m := s.convert(e, false).(*Message); m.Kind != "unsupported" || m.Text == "Studio" || m.Ref != "" {
		t.Fatal(m)
	}
	forwarded := f.send(t, s, Request{Type: "forward", Chat: peerJID, Message: &Message{ID: "first", Chat: groupJID, Sender: meJID, Kind: "text", Text: "test", ForwardingScore: 4}})
	if forwarded.ForwardingScore != 5 || !forwarded.Forwarded {
		t.Fatal(forwarded)
	}
}
