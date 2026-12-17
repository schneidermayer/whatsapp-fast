package main

import (
	"cmp"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
)

type contact struct {
	Community string   `json:"community,omitempty"`
	ID        string   `json:"id"`
	Name      string   `json:"name"`
	Group     bool     `json:"group"`
	Members   []string `json:"members,omitzero"`
	Admins    []string `json:"admins,omitzero"`
}

func (s *session) contacts(list ...contact) {
	for chunk := range slices.Chunk(list, 200) {
		s.emit(event{"type": "contacts", "contacts": chunk})
	}
}

// One app state sync can include thousands of address book changes.
func (s *session) requestContacts() {
	select {
	case s.refresh <- struct{}{}:
	default:
	}
}

func (s *session) refreshContacts() {
	last := make(map[string]string)
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-s.refresh:
			// A burst of contact and push-name events should cause one
			// database query. The store may still be applying sync changes.
			select {
			case <-time.After(150 * time.Millisecond):
			case <-s.ctx.Done():
				return
			}
			select {
			case <-s.refresh:
			default:
			}
			if s.client.Store.Contacts == nil {
				continue
			}
			contacts, err := s.client.Store.Contacts.GetAllContacts(s.ctx)
			if err == nil {
				var changed []contact
				for _, c := range s.people(contacts) {
					if last[c.ID] == c.Name {
						continue
					}
					last[c.ID] = c.Name
					changed = append(changed, c)
				}
				s.contacts(changed...)
			}
		}
	}
}

func (s *session) people(contacts map[types.JID]types.ContactInfo) []contact {
	// When the server returns both a phone number and a linked ID for the
	// same person, prefer the local address book name over a push name.
	names := make(map[string]types.ContactInfo, len(contacts))
	for jid, c := range contacts {
		if !isPerson(jid) {
			continue
		}
		id := normalize(s.client, jid)
		prev := names[id]
		if jid.Server == types.HiddenUserServer {
			c, prev = prev, c
		}
		names[id] = types.ContactInfo{FullName: cmp.Or(c.FullName, prev.FullName),
			FirstName: cmp.Or(c.FirstName, prev.FirstName), BusinessName: cmp.Or(c.BusinessName, prev.BusinessName),
			PushName: cmp.Or(c.PushName, prev.PushName), RedactedPhone: cmp.Or(c.RedactedPhone, prev.RedactedPhone)}
	}
	out := make([]contact, 0, len(names))
	for id, c := range names {
		name := cmp.Or(c.FullName, c.FirstName, c.BusinessName, c.PushName, c.RedactedPhone)
		if name != "" {
			out = append(out, contact{ID: id, Name: name})
		}
	}
	return out
}

func (s *session) group(info *types.GroupInfo) contact {
	g := contact{ID: info.JID.String(), Name: info.Name, Group: true, Members: []string{}, Admins: []string{}}
	if info.IsParent {
		g.Community = g.ID
	} else if !info.LinkedParentJID.IsEmpty() {
		g.Community = info.LinkedParentJID.String()
	}
	for _, p := range info.Participants {
		if p.Error != 0 {
			continue
		}
		jid := cmp.Or(p.PhoneNumber, p.JID, p.LID)
		if isPerson(jid) {
			id := normalize(s.client, jid)
			g.Members = append(g.Members, id)
			if p.IsAdmin || p.IsSuperAdmin {
				g.Admins = append(g.Admins, id)
			}
		}
	}
	if info.AddressingMode != "" {
		s.messages.setGroupMode(g.ID, info.AddressingMode)
	}
	s.messages.setTimer(g.ID, info.DisappearingTimer, time.Now().Unix())
	return g
}

func (s *session) joinedGroups() {
	ctx, cancel := context.WithTimeout(s.ctx, 30*time.Second)
	defer cancel()
	groups, err := s.transport.GetJoinedGroups(ctx)
	if err != nil {
		return
	}
	list := make([]contact, 0, len(groups))
	for _, group := range groups {
		list = append(list, s.group(group))
	}
	s.contacts(list...)
}

func (s *session) members(ctx context.Context, chat types.JID) error {
	if chat.Server != types.GroupServer {
		return errors.New("Select a group to view its members")
	}
	info, err := s.transport.GetGroupInfo(ctx, chat)
	if err != nil {
		return errors.New("Could not load group members")
	}
	s.contacts(s.group(info))
	return nil
}

func groupRequest(r Request, self types.JID) (whatsmeow.ReqCreateGroup, error) {
	req := whatsmeow.ReqCreateGroup{Name: strings.TrimSpace(r.Text)}
	if req.Name == "" || utf8.RuneCountInString(req.Name) > 100 {
		return req, errors.New("Enter a group name of up to 100 characters")
	}
	seen := map[types.JID]bool{self.ToNonAD(): true}
	for _, id := range r.Members {
		jid, err := parseJID(id)
		if err != nil || !isPerson(jid) {
			return req, errors.New("Invalid group member")
		}
		if !seen[jid] {
			req.Participants = append(req.Participants, jid)
			seen[jid] = true
		}
	}
	if len(req.Participants) == 0 {
		return req, errors.New("Select at least one other member")
	}
	return req, nil
}

func (s *session) createGroup(ctx context.Context, r Request) error {
	req, err := groupRequest(r, s.client.Store.GetJID())
	if err != nil {
		return err
	}
	info, err := s.transport.CreateGroup(ctx, req)
	if err != nil {
		return errors.New("WhatsApp could not create the group")
	}
	g := s.group(info)
	s.contacts(g)
	s.emit(event{"type": "ack", "request": r.Request, "chat": g.ID, "id": g.ID})
	if info.IsParent {
		g.Community = g.ID
	} else if !info.LinkedParentJID.IsEmpty() {
		g.Community = info.LinkedParentJID.String()
	}
	for _, p := range info.Participants {
		if p.Error != 0 {
			s.emit(failure("", errors.New("The group was created but WhatsApp could not add everyone.")))
			break
		}
	}
	return nil
}

func (s *session) avatarPath(id string) string {
	return filepath.Join(s.dir, "Avatars", fmt.Sprintf("%x.jpg", sha256.Sum256([]byte(id))))
}

// Only fetch thumbnails as the UI requests them. A missing or private
// profile picture is normal, so let the app use initials in that case.
func (s *session) avatar(ctx context.Context, chat types.JID) string {
	if chat == types.StatusBroadcastJID {
		return ""
	}
	path := s.avatarPath(chat.String())
	if info, err := os.Stat(path); err == nil && time.Since(info.ModTime()) < 24*time.Hour {
		return path
	}
	if !s.transport.IsLoggedIn() {
		return ""
	}
	pic, err := s.transport.GetProfilePictureInfo(ctx, chat, &whatsmeow.GetProfilePictureParams{Preview: true})
	if err != nil || pic == nil {
		if errors.Is(err, whatsmeow.ErrProfilePictureUnauthorized) || errors.Is(err, whatsmeow.ErrProfilePictureNotSet) {
			os.Remove(path)
		}
		return ""
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, pic.URL, nil)
	if err != nil || req.URL.Scheme != "https" {
		return ""
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return ""
	}
	const limit = 1 << 20
	b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil || len(b) > limit || !strings.HasPrefix(http.DetectContentType(b), "image/") {
		return ""
	}
	if os.MkdirAll(filepath.Dir(path), 0700) != nil || os.WriteFile(path, b, 0600) != nil {
		return ""
	}
	return path
}

func (s *session) leftGroup(chat types.JID) {
	// A departed account cannot query the roster. Empty arrays explicitly
	// clear the previous roster and privileges while preserving old chats.
	s.contacts(contact{ID: chat.String(), Group: true, Members: []string{}, Admins: []string{}})
}

func (s *session) groupAction(ctx context.Context, r Request) error {
	chat, err := parseJID(r.Chat)
	if err != nil || chat.Server != types.GroupServer {
		return errors.New("Select a WhatsApp group")
	}
	switch r.Kind {
	case "leave":
		if err = s.transport.LeaveGroup(ctx, chat); err != nil {
			return errors.New("WhatsApp could not leave the group")
		}
	case "rename":
		name := strings.TrimSpace(r.Text)
		if name == "" || utf8.RuneCountInString(name) > 100 {
			return errors.New("Enter a group name of up to 100 characters")
		}
		if err = s.transport.SetGroupName(ctx, chat, name); err != nil {
			return errors.New("WhatsApp could not rename the group")
		}
	case "add", "remove", "promote", "demote":
		if len(r.Members) != 1 {
			return errors.New("Choose one group member")
		}
		person, err := parseJID(r.Members[0])
		if err != nil || !isPerson(person) || person == s.client.Store.GetJID().ToNonAD() || person == s.client.Store.GetLID().ToNonAD() {
			return errors.New("Choose another WhatsApp contact")
		}
		// The local contact ID may be a phone number even when WhatsApp
		// requires a privacy-preserving ID to modify an existing participant.
		if r.Kind != "add" {
			info, err := s.transport.GetGroupInfo(ctx, chat)
			if err != nil {
				return errors.New("Could not verify the group roster")
			}
			i := slices.IndexFunc(info.Participants, func(p types.GroupParticipant) bool {
				return p.Error == 0 && (p.PhoneNumber == person || p.JID == person || p.LID == person || normalize(s.client, p.JID) == r.Members[0])
			})
			if i < 0 {
				return errors.New("This contact is no longer a group member")
			}
			person = cmp.Or(info.Participants[i].JID, person)
		}
		changes, err := s.transport.UpdateGroupParticipants(ctx, chat, []types.JID{person}, whatsmeow.ParticipantChange(r.Kind))
		if err != nil || len(changes) != 1 || changes[0].Error != 0 || changes[0].AddRequest != nil {
			return errors.New("WhatsApp did not confirm the change. Check group permissions and the contact’s privacy settings.")
		}
	default:
		return errors.New("Unknown group action")
	}
	s.emit(event{"type": "ack", "request": r.Request, "chat": r.Chat, "id": r.Chat})
	if r.Kind == "leave" {
		s.leftGroup(chat)
	} else if err := s.members(ctx, chat); err != nil {
		// The mutation already succeeded. Never tell the app to retry it.
		s.emit(failure("", errors.New("The group changed, but its details could not be refreshed.")))
	}
	return nil
}
