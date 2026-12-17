package main

import (
	"cmp"
	"context"
	"errors"
	"strings"
	"unicode/utf8"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type Poll struct {
	Options    []string          `json:"options"`
	Limit      uint32            `json:"limit"`
	WireChat   string            `json:"wireChat,omitempty"`
	WireSender string            `json:"wireSender,omitempty"`
	Votes      map[string]Ballot `json:"votes,omitempty"`
}

type Ballot struct {
	Choices   [][]byte `json:"choices"`
	Timestamp int64    `json:"timestamp"`
}

func pollContent(m *waE2E.Message) *waE2E.PollCreationMessage {
	return cmp.Or(m.PollCreationMessage, m.PollCreationMessageV2, m.PollCreationMessageV3, m.PollCreationMessageV5, m.PollCreationMessageV6)
}

func validOptions(options []string) bool {
	if len(options) < 2 || len(options) > 12 {
		return false
	}
	seen := make(map[string]bool, len(options))
	for _, name := range options {
		name = strings.TrimSpace(name)
		if name == "" || utf8.RuneCountInString(name) > 100 || seen[name] {
			return false
		}
		seen[name] = true
	}
	return true
}

func (s *messageService) createPoll(r Request) (*waE2E.Message, error) {
	name := strings.TrimSpace(r.Text)
	if r.Message != nil || name == "" || utf8.RuneCountInString(name) > 255 || !validOptions(r.Options) {
		return nil, errors.New("Enter a question and 2–12 different poll options")
	}
	limit := 1
	if r.Active {
		limit = 0
	}
	msg := s.client.BuildPollCreation(name, r.Options, limit)
	msg.PollCreationMessage.ContextInfo = s.context(r.Chat)
	return msg, nil
}

func (s *messageService) vote(ctx context.Context, r Request, chat types.JID) (*waE2E.Message, error) {
	m := r.Message
	p := m.Poll
	if m.Kind != "poll" || p == nil || !validOptions(p.Options) || r.Options == nil || (p.Limit > 0 && len(r.Options) > int(p.Limit)) {
		return nil, errors.New("Check your poll selection")
	}
	remaining := make(map[string]bool, len(p.Options))
	for _, name := range p.Options {
		remaining[name] = true
	}
	for _, name := range r.Options {
		if !remaining[name] {
			return nil, errors.New("Invalid poll option")
		}
		delete(remaining, name)
	}
	sender, err := parseJID(p.WireSender)
	wireChat, chatErr := parseJID(p.WireChat)
	if err != nil || chatErr != nil || !isPerson(sender) || normalize(s.client, wireChat) != chat.String() || normalize(s.client, sender) != m.Sender {
		return nil, errors.New("The original poll is unavailable")
	}
	info := types.MessageInfo{ID: m.ID, MessageSource: types.MessageSource{
		Chat: wireChat, Sender: sender, IsFromMe: m.Mine, IsGroup: chat.Server == types.GroupServer,
	}}
	if s.client.Store.MsgSecrets != nil {
		if wire, err := s.client.BuildPollVote(ctx, &info, r.Options); err == nil {
			return wire, nil
		}
	}
	return nil, errors.New("This device cannot vote in that poll. Open it on your phone.")
}

func ballot(choices [][]byte, at int64) Ballot {
	if choices == nil {
		choices = [][]byte{}
	}
	return Ballot{Choices: choices, Timestamp: at}
}

// Use the original addresses to build encrypted votes. Only the helper's
// device store holds the poll secret.
func (s *messageService) readPoll(evt *events.Message, p *waE2E.PollCreationMessage) *Poll {
	if p.GetPollType() != waE2E.PollType_POLL || p.GetPollContentType() == waE2E.PollContentType_IMAGE ||
		p.GetHideParticipantName() || p.GetEndTime() != 0 || p.GetAllowAddOption() || p.GetShuffleOptions() ||
		evt.SourceWebMsg.GetPollAdditionalMetadata().GetPollInvalidated() {
		return nil
	}
	poll := &Poll{Limit: p.GetSelectableOptionsCount(), WireChat: evt.Info.Chat.ToNonAD().String(), WireSender: evt.Info.Sender.ToNonAD().String()}
	for _, option := range p.GetOptions() {
		poll.Options = append(poll.Options, option.GetOptionName())
	}
	if !validOptions(poll.Options) {
		return nil
	}
	for _, update := range evt.SourceWebMsg.GetPollUpdates() {
		key := update.GetPollUpdateMessageKey()
		if key == nil || update.GetVote() == nil {
			continue
		}
		voter := "me"
		if !key.GetFromMe() {
			jid := evt.Info.Chat
			if jid.Server == types.GroupServer {
				jid, _ = parseJID(key.GetParticipant())
			}
			if !isPerson(jid) {
				continue
			}
			voter = normalize(s.client, jid)
		}
		if poll.Votes == nil {
			poll.Votes = make(map[string]Ballot)
		}
		at := cmp.Or(update.GetSenderTimestampMS(), update.GetServerTimestampMS())
		if at >= poll.Votes[voter].Timestamp {
			poll.Votes[voter] = ballot(update.GetVote().GetSelectedOptions(), at)
		}
	}
	return poll
}
