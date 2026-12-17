package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type Message struct {
	Poll            *Poll             `json:"poll,omitempty"`
	Vote            *Ballot           `json:"vote,omitempty"`
	Card            *card             `json:"card,omitempty"`
	ForwardingScore uint32            `json:"forwardingScore,omitempty"`
	ID              string            `json:"id"`
	Chat            string            `json:"chat"`
	Sender          string            `json:"sender"`
	Name            string            `json:"name"`
	Mine            bool              `json:"mine"`
	Unread          bool              `json:"unread,omitempty"`
	Starred         bool              `json:"starred,omitempty"`
	Time            int64             `json:"time"`
	Kind            string            `json:"kind"`
	Text            string            `json:"text"`
	Target          string            `json:"target,omitempty"`
	Quote           string            `json:"quote,omitempty"`
	QuoteText       string            `json:"quoteText,omitempty"`
	QuoteName       string            `json:"quoteName,omitempty"`
	Forwarded       bool              `json:"forwarded,omitempty"`
	Mentions        []string          `json:"mentions,omitempty"`
	MentionAliases  map[string]string `json:"mentionAliases,omitempty"`
	Filename        string            `json:"filename,omitempty"`
	Path            string            `json:"path,omitempty"`
	Ref             string            `json:"ref,omitempty"`
	Thumbnail       []byte            `json:"thumbnail,omitempty"`
	Waveform        []byte            `json:"waveform,omitempty"`
	Seconds         uint32            `json:"seconds,omitempty"`
	Expires         int64             `json:"expires,omitempty"`
}

type messageTransport interface {
	SendMessage(context.Context, types.JID, *waE2E.Message, ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error)
	UploadReader(context.Context, io.Reader, io.ReadWriteSeeker, whatsmeow.MediaType) (whatsmeow.UploadResponse, error)
	DownloadToFile(context.Context, whatsmeow.DownloadableMessage, whatsmeow.File) error
}

type messageService struct {
	client    *whatsmeow.Client
	transport messageTransport
	mediaDir  string
	emit      func(any)

	timerPath string
	mu        sync.Mutex
	timers    map[string]messageTimer
	modes     map[string]types.AddressingMode
	dirty     bool
}

type messageTimer struct {
	Duration  uint32
	Timestamp int64
}

func newMessageService(client *whatsmeow.Client, dir string, emit func(any)) (*messageService, error) {
	s := &messageService{
		client: client, transport: client, emit: emit,
		mediaDir: filepath.Join(dir, "Media"), timerPath: filepath.Join(dir, "timers.json"),
		timers: make(map[string]messageTimer),
		modes:  make(map[string]types.AddressingMode),
	}
	if err := privateDir(s.mediaDir); err != nil {
		return nil, err
	}
	if data, err := os.ReadFile(s.timerPath); err == nil {
		if json.Unmarshal(data, &s.timers) != nil || s.timers == nil {
			return nil, errors.New("Could not read the disappearing message settings")
		}
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	return s, nil
}

func (s *messageService) setGroupMode(chat string, mode types.AddressingMode) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.modes[chat] = mode
}

func (s *session) changeTimer(ctx context.Context, r Request) error {
	chat, err := parseJID(r.Chat)
	if err != nil || chat == types.StatusBroadcastJID || r.Timer == nil {
		return errors.New("Choose a chat and a disappearing message timer")
	}
	duration := time.Duration(*r.Timer) * time.Second
	switch duration {
	case whatsmeow.DisappearingTimerOff, whatsmeow.DisappearingTimer24Hours, whatsmeow.DisappearingTimer7Days, whatsmeow.DisappearingTimer90Days:
	default:
		return errors.New("Unsupported disappearing message timer")
	}
	at := time.Now()
	if err := s.transport.SetDisappearingTimer(ctx, chat, duration, at); err != nil {
		return errors.New("WhatsApp could not change disappearing messages. Check chat permissions and reconnect.")
	}
	s.messages.setTimer(r.Chat, *r.Timer, at.Unix())
	s.messages.saveTimers()
	s.emit(event{"type": "ack", "request": r.Request, "chat": r.Chat})
	return nil
}

func (s *messageService) emitTimers() {
	active := make(map[string]uint32)
	for id, t := range s.timers {
		if t.Duration != 0 {
			active[id] = t.Duration
		}
	}
	s.emit(event{"type": "timers", "timers": active, "history": true})
}

func (s *messageService) setTimer(chat string, seconds uint32, timestamp int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	t := messageTimer{Duration: seconds, Timestamp: timestamp}
	if old := s.timers[chat]; old.Timestamp <= timestamp && old != t {
		s.timers[chat] = t
		s.dirty = true
		if old.Duration != seconds {
			s.emit(event{"type": "timers", "timers": map[string]uint32{chat: seconds}})
		}
	}
}

func (s *messageService) saveTimers() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.dirty {
		return
	}
	data, err := json.Marshal(s.timers)
	if err == nil {
		err = os.WriteFile(s.timerPath+".tmp", data, 0600)
	}
	if err == nil {
		err = os.Rename(s.timerPath+".tmp", s.timerPath)
	}
	if err != nil {
		os.Remove(s.timerPath + ".tmp")
		s.emit(failure("", errors.New("Could not save the disappearing message settings")))
	} else {
		s.dirty = false
	}
}

// Convert a WhatsApp frame once. Returning nil keeps invisible control frames
// (key distribution, receipt protocols, timer updates) out of chat history.
func (s *messageService) convert(evt *events.Message, history bool) any {
	if evt == nil || evt.Info.ID == "" || evt.Message == nil || evt.Info.Timestamp.Unix() <= 0 {
		return nil
	}
	msg, info := evt.Message, evt.Info
	if info.IsIncomingBroadcast() {
		info.Chat = info.Sender
	}
	if !isPerson(info.Chat) && info.Chat.Server != types.GroupServer && info.Chat != types.StatusBroadcastJID {
		return nil
	}
	chat := normalize(s.client, info.Chat)
	if !history && info.Chat.Server == types.GroupServer && info.AddressingMode != "" {
		s.setGroupMode(chat, info.AddressingMode)
	}
	sender := chat
	if info.Sender != info.Chat {
		sender = normalize(s.client, info.Sender)
	}
	m := &Message{ID: info.ID, Chat: chat, Sender: sender, Mine: info.IsFromMe, Name: info.PushName, Time: info.Timestamp.Unix()}
	// ParseWebMessage unwraps edits and replaces the event ID with the
	// target ID. Recover the action so it isn't dropped as a duplicate.
	if evt.SourceWebMsg != nil && evt.IsEdit {
		if edit := evt.RawMessage.GetEditedMessage().GetMessage(); edit != nil {
			msg = edit
			m.ID = evt.SourceWebMsg.GetKey().GetID()
		}
	}
	// Albums arrive as a header and individual associated photo/video frames.
	if child := msg.GetAssociatedChildMessage().GetMessage(); child != nil &&
		(child.ImageMessage != nil || child.VideoMessage != nil) && !isViewOnce(msg) {
		msg = child
	}
	var ci *waE2E.ContextInfo
	if evt.IsViewOnce || isViewOnce(msg) {
		m.Kind, m.Text = "unsupported", "View once · Open on your phone"
	} else if p := msg.GetProtocolMessage(); p != nil {
		if p.Type == nil {
			return nil
		}
		switch p.GetType() {
		case waE2E.ProtocolMessage_EPHEMERAL_SETTING:
			at := p.GetEphemeralSettingTimestamp()
			if at == 0 {
				at = m.Time
			}
			s.setTimer(chat, p.GetEphemeralExpiration(), at)
			return nil
		case waE2E.ProtocolMessage_REVOKE:
			m.Kind = "delete"
		case waE2E.ProtocolMessage_MESSAGE_EDIT:
			m.Kind = "edit"
			_, m.Text, _, ci = describe(p.GetEditedMessage())
		default:
			return nil
		}
		m.Target = p.GetKey().GetID()
		if m.Target == "" {
			return nil
		}
	} else if update := msg.PollUpdateMessage; update != nil {
		m.Kind, m.Target = "vote", update.GetPollCreationMessageKey().GetID()
		if m.Target == "" || s.client.Store.MsgSecrets == nil || update.GetVote() == nil {
			return nil
		}
		vote, err := s.client.DecryptPollVote(context.Background(), evt)
		if err != nil {
			return nil
		}
		m.Vote = new(ballot(vote.GetSelectedOptions(), update.GetSenderTimestampMS()))
	} else if p := pollContent(msg); p != nil {
		ci = p.ContextInfo
		m.Poll = s.readPoll(evt, p)
		if m.Poll == nil {
			m.Kind, m.Text = "unsupported", "Poll · "+p.GetName()
		} else {
			m.Kind, m.Text = "poll", p.GetName()
		}
	} else if msg.ReactionMessage != nil || msg.EncReactionMessage != nil {
		r := msg.ReactionMessage
		if r == nil {
			var err error
			r, err = s.client.DecryptReaction(context.Background(), evt)
			if err != nil {
				return nil
			}
		}
		m.Kind, m.Text, m.Target = "reaction", r.GetText(), r.GetKey().GetID()
		if m.Target == "" {
			return nil
		}
	} else {
		m.Kind, m.Text, m.Filename, ci = describe(msg)
		if m.Kind == "" {
			return nil
		}
		m.Ref = mediaReference(msg, m.Kind)
		m.previewMedia(msg)
		m.Card = messageCard(msg)
	}
	m.ForwardingScore = ci.GetForwardingScore()
	m.Forwarded = ci.GetIsForwarded() || ci.GetForwardingScore() > 0
	m.Mentions = ci.GetMentionedJID()
	// Preserve wire IDs in the text, including when quoting and forwarding.
	// The UI uses these local aliases only for rendering names.
	for _, id := range m.Mentions {
		if jid, err := parseJID(id); err == nil && jid.Server == types.HiddenUserServer {
			if alias := normalize(s.client, jid); alias != id {
				if m.MentionAliases == nil {
					m.MentionAliases = make(map[string]string)
				}
				m.MentionAliases[id] = alias
			}
		}
	}
	m.Quote = ci.GetStanzaID()
	if m.Quote != "" {
		m.QuoteText = quotePreview(ci.GetQuotedMessage())
		if jid, err := parseJID(ci.GetParticipant()); err == nil {
			m.QuoteName = normalize(s.client, jid)
		}
	}

	seconds := ci.GetExpiration()
	if history && seconds == 0 {
		seconds = evt.SourceWebMsg.GetEphemeralDuration()
	}
	if ci != nil && ci.EphemeralSettingTimestamp != nil && info.Chat != types.StatusBroadcastJID {
		s.setTimer(chat, seconds, ci.GetEphemeralSettingTimestamp())
	}
	if seconds > 0 {
		m.Expires = m.Time + int64(seconds)
	}
	if history {
		if expiry := int64(evt.SourceWebMsg.GetEphemeralExpirationTimestamp()); expiry > 0 && (m.Expires == 0 || expiry < m.Expires) {
			m.Expires = expiry
		}
	}
	if info.Chat == types.StatusBroadcastJID && (m.Expires == 0 || m.Expires > m.Time+86400) {
		m.Expires = m.Time + 86400
	}
	if evt.IsEphemeral && m.Expires == 0 {
		// With no lifetime we cannot safely retain ephemeral content.
		return nil
	}
	if m.expired() {
		return nil
	}
	return m
}

func (m *Message) expired() bool { return m.Expires > 0 && m.Expires <= time.Now().Unix() }

// History sync carries a snapshot of reactions attached to the original message.
func (s *messageService) reactions(evt *events.Message) []any {
	var out []any
	for _, r := range evt.SourceWebMsg.GetReactions() {
		key := r.GetKey()
		if key.GetID() == "" || r.GetText() == "" {
			continue
		}
		sender := evt.Info.Chat
		if key.GetFromMe() {
			sender = s.client.Store.GetJID()
		} else if key.GetParticipant() != "" {
			var err error
			sender, err = types.ParseJID(key.GetParticipant())
			if err != nil {
				continue
			}
		}
		if !isPerson(sender) {
			continue
		}
		out = append(out, &Message{
			ID: key.GetID(), Chat: normalize(s.client, evt.Info.Chat), Sender: normalize(s.client, sender),
			Kind: "reaction", Target: evt.Info.ID, Mine: key.GetFromMe(), Text: r.GetText(), Time: r.GetSenderTimestampMS() / 1000,
		})
	}
	return out
}

func isViewOnce(m *waE2E.Message) bool {
	return m.GetImageMessage().GetViewOnce() || m.GetVideoMessage().GetViewOnce() ||
		m.GetAudioMessage().GetViewOnce() || m.GetExtendedTextMessage().GetViewOnce() ||
		m.GetPtvMessage().GetViewOnce() || m.GetViewOnceMessage() != nil ||
		m.GetViewOnceMessageV2() != nil || m.GetViewOnceMessageV2Extension() != nil
}

func describe(m *waE2E.Message) (kind, text, filename string, ci *waE2E.ContextInfo) {
	switch {
	case m == nil:
		return
	case m.Conversation != nil:
		return "text", m.GetConversation(), "", nil
	case m.ExtendedTextMessage != nil:
		x := m.ExtendedTextMessage
		return "text", x.GetText(), "", x.ContextInfo
	case m.ImageMessage != nil:
		x := m.ImageMessage
		return "image", x.GetCaption(), "", x.ContextInfo
	case m.VideoMessage != nil || m.PtvMessage != nil:
		x := m.VideoMessage
		if x == nil {
			x = m.PtvMessage
		}
		return "video", x.GetCaption(), "", x.ContextInfo
	case m.AudioMessage != nil:
		x := m.AudioMessage
		if x.GetPTT() {
			return "voice", x.GetCaption(), "", x.ContextInfo
		}
		return "audio", x.GetCaption(), "", x.ContextInfo
	case m.DocumentMessage != nil:
		x := m.DocumentMessage
		name := filepath.Base(x.GetFileName())
		if name == "." || name == ".." || name == "/" {
			name = "Document"
		}
		return "document", x.GetCaption(), name, x.ContextInfo
	case m.StickerMessage != nil:
		return "sticker", "", "", m.StickerMessage.ContextInfo
	case m.ContactMessage != nil:
		return "contact", "Contact · " + m.ContactMessage.GetDisplayName(), "", m.ContactMessage.ContextInfo
	case m.LocationMessage != nil:
		x := m.LocationMessage
		return "location", strings.TrimSuffix("Location · "+strings.TrimSpace(x.GetName()+" "+x.GetAddress()), " · "), "", x.ContextInfo
	case pollContent(m) != nil:
		poll := pollContent(m)
		return "unsupported", "Poll · " + poll.GetName(), "", poll.ContextInfo
	case m.SenderKeyDistributionMessage != nil || m.PollUpdateMessage != nil ||
		m.PinInChatMessage != nil || m.KeepInChatMessage != nil || m.AlbumMessage != nil:
		return
	}
	return "unsupported", "Open on your phone", "", nil
}

func quotePreview(msg *waE2E.Message) string {
	if isViewOnce(msg) {
		return "View once"
	}
	kind, text, name, _ := describe(msg)
	if text == "" {
		text = name
	}
	if text == "" {
		text = kind
	}
	if len(text) > 160 {
		if runes := []rune(text); len(runes) > 160 {
			text = string(runes[:160]) + "…"
		}
	}
	return strings.TrimSpace(text)
}
