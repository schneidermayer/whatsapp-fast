package main

import (
	"cmp"
	"context"
	"os"
	"slices"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func (s *session) handleEvent(raw any) {
	if s.ctx.Err() != nil {
		return
	}
	switch e := raw.(type) {
	case *events.Connected:
		s.connection("online", "")
		s.requestContacts()
		s.wg.Go(s.joinedGroups)
		s.wg.Go(func() { s.presence(s.ctx) })
	case *events.Disconnected:
		s.active.Store(false)
		s.connection("offline", "Connection lost. Waiting for WhatsApp.")
	case *events.LoggedOut:
		select {
		case s.loggedOut <- struct{}{}:
		default:
		}
	case events.PermanentDisconnect:
		s.connection("offline", e.PermanentDisconnectDescription())
	case *events.AppStateSyncComplete:
		if e.Name == appstate.WAPatchCriticalUnblockLow {
			s.requestContacts()
		} else if e.Name == appstate.WAPatchRegularLow || e.Name == appstate.WAPatchRegularHigh {
			s.cachedSettings()
		}
	case *events.Archive:
		s.settings(chatSetting{Chat: normalize(s.client, e.JID), Archived: new(e.Action.GetArchived())})
	case *events.UnarchiveChatsSetting:
		if e.Action != nil && e.Action.UnarchiveChats != nil {
			s.emit(event{"type": "autoUnarchive", "active": e.Action.GetUnarchiveChats()})
		}
	case *events.Pin:
		s.settings(chatSetting{Chat: normalize(s.client, e.JID), Pinned: new(e.Action.GetPinned())})
	case *events.Mute:
		var until int64
		if e.Action.GetMuted() {
			until = time.UnixMilli(e.Action.GetMuteEndTimestamp()).Unix()
		}
		s.settings(chatSetting{Chat: normalize(s.client, e.JID), MutedUntil: &until})
	case *events.Star:
		s.emit(event{"type": "star", "chat": normalize(s.client, e.ChatJID), "id": e.MessageID, "active": e.Action.GetStarred()})
	case *events.MarkChatAsRead:
		through := e.Action.GetMessageRange().GetLastMessageTimestamp()
		if through <= 0 || through > e.Timestamp.Unix() {
			through = e.Timestamp.Unix()
		}
		s.emit(event{"type": "markRead", "chat": normalize(s.client, e.JID), "time": through, "active": e.Action.GetRead()})
	case *events.PushNameSetting:
		s.wg.Go(func() { s.presence(s.ctx) })
	case *events.Contact:
		if !e.FromFullSync {
			s.requestContacts()
		}
	case *events.PushName, *events.BusinessName:
		s.requestContacts()
	case *events.Picture:
		chat := normalize(s.client, e.JID)
		_ = os.Remove(s.avatarPath(chat))
		s.emit(event{"type": "avatar", "chat": chat, "path": ""})
	case *events.JoinedGroup:
		s.contacts(s.group(&e.GroupInfo))
	case *events.GroupInfo:
		if e.Ephemeral != nil {
			s.messages.setTimer(e.JID.String(), e.Ephemeral.DisappearingTimer, e.Timestamp.Unix())
			s.messages.saveTimers()
		}
		if e.Name != nil {
			s.contacts(contact{ID: e.JID.String(), Name: e.Name.Name, Group: true})
		}
		for _, member := range e.Leave {
			if member.ToNonAD() == s.client.Store.GetJID().ToNonAD() || member.ToNonAD() == s.client.Store.GetLID().ToNonAD() {
				s.leftGroup(e.JID)
				return
			}
		}
		if len(e.Join)+len(e.Leave)+len(e.Promote)+len(e.Demote) > 0 {
			s.wg.Go(func() {
				ctx, cancel := context.WithTimeout(s.ctx, 15*time.Second)
				defer cancel()
				_ = s.members(ctx, e.JID)
			})
		}
	case *events.HistorySync:
		s.history(e.Data)
	case *events.Message:
		if m := s.messages.convert(e, false); m != nil {
			s.emit(event{"type": "messages", "history": false, "messages": []any{m}})
		}
		s.messages.saveTimers()
	case *events.Receipt:
		s.receipt(e)
	case *events.ChatPresence:
		if !e.IsFromMe {
			s.emit(event{"type": "typing", "chat": normalize(s.client, e.Chat), "sender": normalize(s.client, e.Sender),
				"active": e.State == types.ChatPresenceComposing})
		}
	case *events.CallOffer:
		video := e.Data != nil && e.Data.GetChildByTag("video").Tag == "video"
		s.call(e.BasicCallMeta, "offer", video)
	case *events.CallOfferNotice:
		s.call(e.BasicCallMeta, "offer", e.Media == "video")
	case *events.CallAccept:
		s.call(e.BasicCallMeta, "accept", false)
	case *events.CallReject:
		s.call(e.BasicCallMeta, "reject", false)
	case *events.CallTerminate:
		state := "terminate"
		if e.Reason == "timeout" || e.Reason == "missed" {
			state = "missed"
		}
		s.call(e.BasicCallMeta, state, false)
	case *events.AppState:
		s.callLog(e.GetCallLogAction().GetCallLogRecord())
	}
}

func (s *session) receipt(e *events.Receipt) {
	if e.IsFromMe || len(e.MessageIDs) == 0 {
		return
	}
	var state string
	switch e.Type {
	case types.ReceiptTypeRead, types.ReceiptTypePlayed:
		state = "read"
	case types.ReceiptTypeDelivered:
		state = "delivered"
	default:
		return
	}
	s.emit(event{"type": "receipt", "state": state, "chat": normalize(s.client, e.Chat), "ids": e.MessageIDs})
}

const historyBatch = 64

func (s *session) history(h *waHistorySync.HistorySync) {
	if global := h.GetGlobalSettings(); global != nil && global.AutoUnarchiveChats != nil {
		s.emit(event{"type": "autoUnarchive", "active": global.GetAutoUnarchiveChats()})
	}
	// Limit the pipe backlog and UI work per delivery even for large syncs.
	var batch []any
	flush := func() {
		if len(batch) == 0 {
			return
		}
		s.emit(event{"type": "messages", "history": true, "messages": batch})
		batch = nil
	}
	add := func(m any) {
		batch = append(batch, m)
		if len(batch) == historyBatch {
			flush()
		}
	}
	type item struct {
		message   *Message
		reactions []any
	}
	parse := func(chat types.JID, raw *waWeb.WebMessageInfo) item {
		if raw.GetMessage() == nil {
			return item{}
		}
		evt, err := s.client.ParseWebMessage(chat, raw)
		if err != nil {
			return item{}
		}
		if m, ok := s.messages.convert(evt, true).(*Message); ok {
			m.Starred = raw.GetStarred()
			return item{m, s.messages.reactions(evt)}
		}
		return item{}
	}
	emit := func(row item) {
		if row.message != nil {
			add(row.message)
			for _, r := range row.reactions {
				add(r)
			}
		}
	}
	var list []contact
	for _, c := range h.GetInlineContacts() {
		jid, err := parseJID(cmp.Or(c.GetPnJID(), c.GetLidJID()))
		name := cmp.Or(c.GetFullName(), c.GetFirstName(), c.GetUsername())
		if err == nil && isPerson(jid) && name != "" {
			list = append(list, contact{ID: normalize(s.client, jid), Name: name})
		}
	}
	for _, c := range h.GetConversations() {
		id, err := parseJID(c.GetID())
		if err == nil && id.Server == types.GroupServer && c.GetName() != "" {
			list = append(list, contact{ID: id.String(), Name: c.GetName(), Group: true})
		}
	}
	s.contacts(list...)
	if len(h.GetPushnames()) > 0 {
		s.requestContacts()
	}
	for _, raw := range h.GetStatusV3Messages() {
		emit(parse(types.StatusBroadcastJID, raw))
	}
	var settings []chatSetting
	for _, c := range h.GetConversations() {
		chat, err := parseJID(c.GetID())
		if err != nil {
			continue
		}
		if chat.Server == types.HiddenUserServer {
			if pn, err := parseJID(c.GetPnJID()); err == nil && pn.Server == types.DefaultUserServer {
				chat = pn
			}
		}
		if chat != types.StatusBroadcastJID && (c.Archived != nil || c.Pinned != nil || c.MuteEndTime != nil || c.MarkedAsUnread != nil) {
			item := chatSetting{Chat: normalize(s.client, chat), Archived: c.Archived, MarkedUnread: c.MarkedAsUnread}
			if c.Pinned != nil {
				item.Pinned = new(c.GetPinned() > 0)
			}
			if c.MuteEndTime != nil {
				until := int64(c.GetMuteEndTime())
				if until > 1e12 {
					until /= 1000
				}
				item.MutedUntil = &until
			}
			settings = append(settings, item)
		}
		if c.EphemeralExpiration != nil {
			s.messages.setTimer(normalize(s.client, chat), c.GetEphemeralExpiration(), c.GetEphemeralSettingTimestamp())
		}
		// Process originals before later edits, reactions and revocations.
		msgs := slices.Clone(c.GetMessages())
		slices.SortStableFunc(msgs, func(a, b *waHistorySync.HistorySyncMsg) int {
			return cmp.Compare(a.GetMessage().GetMessageTimestamp(), b.GetMessage().GetMessageTimestamp())
		})
		// Read backward only through the unread suffix. Outgoing messages,
		// reactions and invisible control frames do not consume unread slots.
		var tail []item
		for n := c.GetUnreadCount(); n > 0 && len(msgs) > 0 && chat != types.StatusBroadcastJID; {
			if s.ctx.Err() != nil {
				return
			}
			i := len(msgs) - 1
			row := parse(chat, msgs[i].GetMessage())
			msgs = msgs[:i]
			if row.message == nil {
				continue
			}
			if !row.message.Mine && row.message.Target == "" {
				row.message.Unread = true
				n--
			}
			tail = append(tail, row)
		}
		for _, raw := range msgs {
			if s.ctx.Err() != nil {
				return
			}
			emit(parse(chat, raw.GetMessage()))
		}
		for _, row := range slices.Backward(tail) {
			emit(row)
		}
	}
	flush()
	s.settings(settings...)
	s.messages.saveTimers()
	// Call history uses individual events. Don't overload the main thread
	// with calls that the app's 200-entry recents list would discard.
	calls := h.GetCallLogRecords()
	if len(calls) > 200 {
		calls = slices.Clone(calls)
		slices.SortFunc(calls, func(a, b *waSyncAction.CallLogRecord) int { return cmp.Compare(b.GetStartTime(), a.GetStartTime()) })
		calls = calls[:200]
	}
	for _, record := range calls {
		s.callLog(record)
	}
}
