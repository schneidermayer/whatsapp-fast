package main

import (
	"context"
	"errors"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/types"
)

type chatSetting struct {
	Chat         string `json:"chat"`
	Archived     *bool  `json:"archived,omitempty"`
	Pinned       *bool  `json:"pinned,omitempty"`
	MutedUntil   *int64 `json:"mutedUntil,omitempty"`
	MarkedUnread *bool  `json:"markedUnread,omitempty"`
}

func (s *session) settings(rows ...chatSetting) {
	if len(rows) != 0 {
		s.emit(event{"type": "settings", "settings": rows})
	}
}

// A full sync updates whatsmeow's store without dispatching individual changes.
// Read it in one pass. A default value on a mute-only row says nothing about
// the chat's archive status, which may have arrived through history instead.
func (s *session) cachedSettings() {
	own := s.client.Store.GetJID()
	if own.IsEmpty() {
		return
	}
	rows, err := s.db.QueryContext(s.ctx, `
		SELECT chat_jid, archived, pinned, muted_until FROM whatsmeow_chat_settings
		WHERE our_jid=? AND (archived OR pinned OR muted_until<>0)`, own.String())
	if err != nil {
		return
	}
	defer rows.Close()
	var list []chatSetting
	for rows.Next() {
		var chat types.JID
		var archived, pinned bool
		var until int64
		if rows.Scan(&chat, &archived, &pinned, &until) != nil || (!isPerson(chat) && chat.Server != types.GroupServer) {
			continue
		}
		item := chatSetting{Chat: normalize(s.client, chat)}
		if archived {
			item.Archived = &archived
		}
		if pinned {
			item.Pinned = &pinned
		}
		if until != 0 {
			item.MutedUntil = &until
		}
		list = append(list, item)
	}
	s.settings(list...)
}

func (s *session) changeSetting(ctx context.Context, r Request) error {
	chat, err := parseJID(r.Chat)
	if err != nil || chat == types.StatusBroadcastJID {
		return errors.New("Choose a chat")
	}
	if chat.Server == types.DefaultUserServer && s.client.Store.LIDs != nil {
		if lid, err := s.client.Store.GetAltJID(ctx, chat); err == nil && !lid.IsEmpty() {
			chat = lid
		}
	}
	var patch appstate.PatchInfo
	switch r.Type {
	case "archive":
		var last time.Time
		if r.Time > 0 {
			last = time.Unix(r.Time, 0)
		}
		patch = appstate.BuildArchive(chat, r.Active, last, nil)
	case "pin":
		patch = appstate.BuildPin(chat, r.Active)
	case "markRead":
		if r.Time <= 0 {
			return errors.New("Choose a message to mark through")
		}
		patch = appstate.BuildMarkChatAsRead(chat, r.Active, time.Unix(r.Time, 0), nil)
	case "mute":
		var until *int64
		if r.Active && r.Time > 0 {
			if r.Time <= time.Now().Unix() {
				return errors.New("This mute has already expired")
			}
			until = new(time.Unix(r.Time, 0).UnixMilli())
		}
		patch = appstate.BuildMuteAbs(chat, r.Active, until)
	case "star":
		m := r.Message
		if m == nil || m.Chat != r.Chat || m.ID == "" || m.Kind == "delete" || m.expired() {
			return errors.New("That message is unavailable")
		}
		sender := chat // Direct chats and our own messages use participant index "0".
		if chat.Server == types.GroupServer && !m.Mine {
			sender, err = s.messages.participant(ctx, chat, m.Sender)
			if err != nil {
				return err
			}
		}
		patch = appstate.BuildStar(chat, sender, m.ID, m.Mine, r.Active)
	default:
		return errors.New("Unknown chat setting")
	}
	if err = s.transport.SendAppState(ctx, patch); err != nil {
		return errors.New("WhatsApp could not update that setting. Try again after syncing.")
	}
	s.emit(event{"type": "ack", "request": r.Request, "chat": r.Chat})
	return nil
}
