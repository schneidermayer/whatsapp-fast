package main

import (
	"context"
	"errors"
	"path/filepath"
	"regexp"
	"strings"
	"unicode/utf8"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func (s *messageService) handle(ctx context.Context, r Request) error {
	chat, err := parseJID(r.Chat)
	if err != nil {
		return err
	}
	m := r.Message
	if (r.Type != "send" && r.Type != "poll") || m != nil {
		if m == nil || m.ID == "" || m.expired() {
			return errors.New("That message is unavailable")
		}
		// The only valid cross-chat quote is a private reply to a status.
		statusReply := r.Type == "send" && m.Chat == types.StatusBroadcastJID.String() && r.Chat == m.Sender && isPerson(chat)
		if r.Type != "forward" && m.Chat != r.Chat && !statusReply {
			return errors.New("The message belongs to another chat")
		}
	}
	if r.Type == "download" {
		return s.download(ctx, r)
	}
	if chat == types.StatusBroadcastJID {
		// Never send a reaction or reply meant for a single contact to the
		// full status audience.
		post := r.Type == "send" && m == nil && len(r.Mentions) == 0 &&
			(r.Path == "" || r.Kind == "image" || r.Kind == "video" || r.Kind == "voice")
		if !post && r.Type != "delete" {
			return errors.New("Reply to the status author privately")
		}
	}
	wire, err := s.outgoing(ctx, r, chat)
	if err != nil {
		return err
	}
	// Uploading a large reply may outlive the quoted message or status.
	if m != nil && m.expired() {
		return errors.New("That message has expired")
	}
	result, err := s.transport.SendMessage(ctx, chat, wire)
	if err != nil {
		return errors.New("WhatsApp could not confirm the message. Check the chat before retrying.")
	}
	evt := (&events.Message{Info: types.MessageInfo{
		MessageSource: types.MessageSource{Chat: chat, Sender: s.client.Store.GetJID(), IsFromMe: true, IsGroup: chat.Server == types.GroupServer},
		ID:            result.ID, Timestamp: result.Timestamp,
	}, RawMessage: wire}).UnwrapRaw()
	var sent *Message
	if r.Type == "vote" {
		sent = &Message{ID: result.ID, Chat: r.Chat, Mine: true, Sender: normalize(s.client, evt.Info.Sender),
			Time: result.Timestamp.Unix(), Kind: "vote", Target: m.ID, Expires: m.Expires,
			Vote: new(ballot(whatsmeow.HashPollOptions(r.Options), wire.PollUpdateMessage.GetSenderTimestampMS()))}
	} else {
		sent, _ = s.convert(evt, false).(*Message)
	}
	if sent != nil {
		if sent.Poll != nil && !result.Sender.IsEmpty() && !result.Chat.IsEmpty() {
			sent.Poll.WireChat = result.Chat.ToNonAD().String()
			sent.Poll.WireSender = result.Sender.ToNonAD().String()
		}
		// Keep the original file available for preview without downloading it.
		if r.Type == "send" && r.Path != "" {
			sent.Path, sent.Filename = r.Path, filepath.Base(r.Path)
		}
		s.emit(event{"type": "messages", "messages": []*Message{sent}, "history": false})
	}
	s.emit(event{"type": "ack", "request": r.Request, "id": result.ID, "chat": r.Chat})
	return nil
}

func (s *messageService) outgoing(ctx context.Context, r Request, chat types.JID) (*waE2E.Message, error) {
	m := r.Message
	switch r.Type {
	case "poll":
		return s.createPoll(r)
	case "vote":
		return s.vote(ctx, r, chat)
	case "react":
		sender, err := s.participant(ctx, chat, m.Sender)
		if err != nil {
			return nil, err
		}
		if utf8.RuneCountInString(r.Text) > 32 {
			return nil, errors.New("Choose a reaction emoji")
		}
		return s.client.BuildReaction(chat, sender, m.ID, r.Text), nil
	case "delete":
		if !m.Mine {
			return nil, errors.New("Only your own messages can be deleted for everyone")
		}
		return s.client.BuildRevoke(chat, types.EmptyJID, m.ID), nil
	case "edit":
		if !m.Mine || m.Kind != "text" {
			return nil, errors.New("Only your own text messages can be edited")
		}
		if strings.TrimSpace(r.Text) == "" {
			return nil, errors.New("Enter text for the edit")
		}
		edited := &waE2E.Message{Conversation: &r.Text}
		return s.client.BuildEdit(chat, m.ID, edited), nil
	case "forward":
		ci := s.context(r.Chat)
		score := min(m.ForwardingScore, 255) + 1
		ci.IsForwarded, ci.ForwardingScore = new(true), &score
		return m.content(ci)
	case "send":
		ci := s.context(r.Chat)
		mentions := make(map[string]string)
		for _, id := range r.Mentions {
			if chat.Server != types.GroupServer {
				return nil, errors.New("Choose a member of this group to mention")
			}
			jid, err := s.participant(ctx, chat, id)
			if err != nil {
				return nil, err
			}
			ci.MentionedJID = append(ci.MentionedJID, jid.String())
			if id != jid.String() {
				number, _, _ := strings.Cut(id, "@")
				mentions["@"+number] = "@" + jid.User
			}
		}
		if len(mentions) > 0 {
			r.Text = mentionToken.ReplaceAllStringFunc(r.Text, func(token string) string {
				if alias, ok := mentions[token]; ok {
					return alias
				}
				return token
			})
		}
		if m != nil {
			sender, err := s.participant(ctx, chat, m.Sender)
			if err != nil {
				return nil, err
			}
			quoted, err := m.content(nil)
			if err != nil {
				return nil, err
			}
			ci.StanzaID, ci.Participant, ci.QuotedMessage = &m.ID, new(sender.String()), quoted
			if m.Chat != r.Chat {
				ci.RemoteJID = &m.Chat
			}
		}
		if r.Path != "" {
			return s.upload(ctx, r, ci)
		}
		if strings.TrimSpace(r.Text) == "" {
			return nil, errors.New("Enter a message")
		}
		if chat == types.StatusBroadcastJID {
			return &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{
				Text: &r.Text, TextArgb: new(uint32(0xffffffff)), BackgroundArgb: new(uint32(0xff00856a)),
				Font: waE2E.ExtendedTextMessage_SYSTEM.Enum(),
			}}, nil
		}
		if ci.StanzaID == nil && len(ci.MentionedJID) == 0 && ci.Expiration == nil {
			return &waE2E.Message{Conversation: &r.Text}, nil
		}
		return &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: &r.Text, ContextInfo: ci}}, nil
	default:
		return nil, errors.New("Unknown message command")
	}
}

var mentionToken = regexp.MustCompile("@[0-9]+")

// Local contacts use phone-number IDs when possible. Inside an LID group,
// never substitute a phone number into the wire format of a quote, reaction,
// or mention. Resolve the matching privacy-preserving WhatsApp ID instead.
func (s *messageService) participant(ctx context.Context, chat types.JID, id string) (types.JID, error) {
	jid, err := parseJID(id)
	if err != nil || !isPerson(jid) {
		return types.EmptyJID, errors.New("Unknown participant")
	}
	if chat.Server != types.GroupServer || jid.Server != types.DefaultUserServer {
		return jid, nil
	}
	s.mu.Lock()
	mode, known := s.modes[chat.String()]
	s.mu.Unlock()
	if !known {
		info, err := s.client.GetGroupInfo(ctx, chat)
		if err != nil {
			return types.EmptyJID, errors.New("Could not check the group’s addressing mode")
		}
		mode = info.AddressingMode
		s.setGroupMode(chat.String(), mode)
	}
	if mode != types.AddressingModeLID {
		return jid, nil
	}
	device := s.client.Store
	if jid == device.GetJID().ToNonAD() && !device.GetLID().IsEmpty() {
		return device.GetLID().ToNonAD(), nil
	}
	if device.LIDs != nil {
		if lid, err := device.GetAltJID(ctx, jid); err == nil && lid.Server == types.HiddenUserServer && !lid.IsEmpty() {
			return lid.ToNonAD(), nil
		}
	}
	return types.EmptyJID, errors.New("Could not resolve the participant’s WhatsApp ID. Reload group members and try again.")
}

func (m *Message) content(ci *waE2E.ContextInfo) (*waE2E.Message, error) {
	if m.Kind == "text" {
		if ci == nil {
			return &waE2E.Message{Conversation: &m.Text}, nil
		}
		return &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: &m.Text, ContextInfo: ci}}, nil
	}
	return m.attachment(ci)
}

func (s *messageService) context(chat string) *waE2E.ContextInfo {
	s.mu.Lock()
	t := s.timers[chat]
	s.mu.Unlock()
	ci := &waE2E.ContextInfo{}
	if t.Duration > 0 {
		ci.Expiration = &t.Duration
		ci.EphemeralSettingTimestamp = &t.Timestamp
	}
	return ci
}
