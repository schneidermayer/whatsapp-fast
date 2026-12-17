package main

import (
	"cmp"
	"context"
	"errors"
	"time"

	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/types"
)

// Retain the original addressing mode only during ringing. The app displays
// normalized IDs, but a rejection must go back to the original caller.
type offer struct {
	meta   types.BasicCallMeta
	sender string
}

func (s *session) call(meta types.BasicCallMeta, state string, video bool) {
	if meta.CallID == "" {
		return
	}
	sender := normalize(s.client, cmp.Or(meta.CallCreator, meta.From))
	chat := sender
	if !meta.GroupJID.IsEmpty() {
		chat = meta.GroupJID.String()
	}
	mine := sender == normalize(s.client, s.client.Store.GetJID())
	if state == "offer" && !mine && meta.GroupJID.IsEmpty() && isPerson(meta.CallCreator) {
		s.calls.Range(func(k, v any) bool {
			if time.Since(v.(offer).meta.Timestamp) > time.Minute {
				s.calls.Delete(k)
			}
			return true
		})
		s.calls.Store(meta.CallID, offer{meta: meta, sender: sender})
	} else {
		s.calls.Delete(meta.CallID)
	}
	s.emit(event{"type": "call", "id": meta.CallID, "sender": sender, "chat": chat,
		"video": video, "time": meta.Timestamp.Unix(), "state": state, "mine": mine, "history": false})
}

func (s *session) rejectCall(ctx context.Context, r Request) error {
	v, ok := s.calls.Load(r.ID)
	if !ok || v.(offer).sender != r.Sender || time.Since(v.(offer).meta.Timestamp) > time.Minute {
		return errors.New("That call is no longer ringing")
	}
	meta := v.(offer).meta
	if err := s.transport.RejectCall(ctx, meta.CallCreator, r.ID); err != nil {
		return errors.New("Could not decline the call")
	}
	s.call(meta, "reject", false)
	return nil
}

func (s *session) callLog(r *waSyncAction.CallLogRecord) {
	if r.GetCallID() == "" || r.GetStartTime() <= 0 {
		return
	}
	sender, _ := types.ParseJID(r.GetCallCreatorJID())
	caller := normalize(s.client, sender)
	chat := caller
	mine := !r.GetIsIncoming()
	if group, err := parseJID(r.GetGroupJID()); err == nil && group.Server == types.GroupServer {
		chat = group.String()
	} else if mine {
		chat = ""
		for _, participant := range r.GetParticipants() {
			if jid, err := types.ParseJID(participant.GetUserJID()); err == nil && isPerson(jid) {
				if id := normalize(s.client, jid); id != caller {
					chat = id
					break
				}
			}
		}
	}
	if chat == "" {
		return
	}
	state := "terminate"
	switch r.GetCallResult() {
	case waSyncAction.CallLogRecord_REJECTED:
		state = "reject"
	case waSyncAction.CallLogRecord_MISSED, waSyncAction.CallLogRecord_UNAVAILABLE:
		state = "missed"
	case waSyncAction.CallLogRecord_UPCOMING, waSyncAction.CallLogRecord_ONGOING:
		return
	}
	start := r.GetStartTime()
	if start > 1e12 {
		start /= 1000
	}
	s.emit(event{"type": "call", "id": r.GetCallID(), "sender": caller, "chat": chat, "video": r.GetIsVideo(),
		"time": start, "state": state, "mine": mine, "history": true})
}
