package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"regexp"
	"sync"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
)

// JSON lines are the only interface. In particular, never put a pairing code,
// chat contents or an attachment path in a diagnostic or process argument.
type Request struct {
	Type     string   `json:"type"`
	Request  string   `json:"request"`
	ID       string   `json:"id"`
	Chat     string   `json:"chat"`
	Text     string   `json:"text"`
	Sender   string   `json:"sender"`
	Path     string   `json:"path"`
	Seconds  uint32   `json:"seconds"`
	Waveform []byte   `json:"waveform"`
	Kind     string   `json:"kind"`
	Active   bool     `json:"active"`
	Time     int64    `json:"time"`
	Timer    *uint32  `json:"timer"`
	Options  []string `json:"options"`
	Mentions []string `json:"mentions"`
	Members  []string `json:"members"`
	IDs      []string `json:"ids"`
	Message  *Message `json:"message"`
}

type event = map[string]any

func writer(out io.Writer, cancel context.CancelFunc) func(any) {
	enc := json.NewEncoder(out)
	enc.SetEscapeHTML(false)
	var mu sync.Mutex
	return func(e any) {
		mu.Lock()
		defer mu.Unlock()
		if err := enc.Encode(e); err != nil {
			cancel()
		}
	}
}

func failure(request string, err error) event {
	return event{"type": "error", "request": request, "text": err.Error()}
}

func requests(ctx context.Context, in io.Reader, emit func(any)) <-chan Request {
	out := make(chan Request)
	go func() {
		defer close(out)
		s := bufio.NewScanner(in)
		s.Buffer(make([]byte, 4096), 4<<20)
		for s.Scan() {
			var r Request
			if json.Unmarshal(s.Bytes(), &r) != nil || r.Type == "" {
				emit(failure("", errors.New("Invalid command")))
				continue
			}
			select {
			case out <- r:
			case <-ctx.Done():
				return
			}
		}
		if s.Err() != nil {
			emit(failure("", errors.New("Could not read the app command")))
		}
	}()
	return out
}

var validJID = regexp.MustCompile(`^([0-9]+@(s\.whatsapp\.net|lid)|[0-9]+(-[0-9]+)?@g\.us|status@broadcast)$`)

func parseJID(value string) (types.JID, error) {
	if !validJID.MatchString(value) {
		return types.EmptyJID, errors.New("Invalid WhatsApp address")
	}
	return types.ParseJID(value)
}

func isPerson(jid types.JID) bool {
	return jid.Server == types.DefaultUserServer || jid.Server == types.HiddenUserServer
}

func normalize(client *whatsmeow.Client, jid types.JID) string {
	jid = jid.ToNonAD()
	if jid.Server == types.HiddenUserServer && client != nil && client.Store != nil {
		// The signed-in account's own LID is known before the contact map
		// finishes syncing. Its roster entry must match the app's self ID.
		if jid == client.Store.GetLID().ToNonAD() && !client.Store.GetJID().IsEmpty() {
			return client.Store.GetJID().ToNonAD().String()
		}
		if client.Store.LIDs == nil {
			return jid.String()
		}
		if pn, err := client.Store.LIDs.GetPNForLID(context.Background(), jid); err == nil && !pn.IsEmpty() {
			return pn.ToNonAD().String()
		}
	}
	return jid.String()
}
