package main

import (
	"context"
	"database/sql"
	"errors"
	"io"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	_ "github.com/mattn/go-sqlite3"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
)

func main() {
	syscall.Umask(0077)
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	emit := writer(os.Stdout, cancel)
	if len(os.Args) != 2 || !filepath.IsAbs(os.Args[1]) {
		emit(failure("", errors.New("Expected an absolute app data directory")))
		os.Exit(1)
	}
	store.SetOSInfo("whatsapp-fast", [3]uint32{0, 1, 0})
	if err := run(ctx, os.Args[1], os.Stdin, emit); err != nil {
		emit(failure("", err))
		os.Exit(1)
	}
}

func privateDir(dir string) error {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() {
		return errors.New("Invalid device directory")
	}
	return os.Chmod(dir, 0700)
}

func run(ctx context.Context, root string, in io.Reader, emit func(any)) error {
	dir := filepath.Join(root, "WhatsAppDevice")
	if err := privateDir(dir); err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(dir, ".lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		return errors.New("Another copy of whatsapp-fast is already using this device")
	}
	commands := requests(ctx, in, emit)
	for ctx.Err() == nil {
		s, err := openSession(ctx, dir, emit)
		if err != nil {
			return err
		}
		next := s.serve(commands)
		s.close()
		switch next {
		case "reconnect":
			continue
		case "loggedOut":
			// Close storage before deleting anything. Never let a late sync
			// event from the previous device leak into the next pairing.
			err := clearDevice(dir)
			emit(event{"type": "connection", "state": "loggedOut", "text": "This device has been unlinked."})
			if err != nil {
				return err
			}
			for {
				select {
				case <-ctx.Done():
					return nil
				case r, ok := <-commands:
					if !ok {
						return nil
					}
					if r.Type != "reconnect" {
						continue
					}
				}
				break
			}
		default:
			return nil
		}
	}
	return nil
}

func clearDevice(dir string) error {
	for _, file := range []string{"whatsapp.db", "whatsapp.db-shm", "whatsapp.db-wal", "whatsapp.db-journal", "Media", "Avatars", "timers.json", "timers.json.tmp"} {
		if err := os.RemoveAll(filepath.Join(dir, file)); err != nil {
			return errors.New("Could not clear the unlinked device data")
		}
	}
	return nil
}

// Keep calls to the account separate from the local device and its store.
// The tests exercise request dispatch without pairing or contacting anyone.
type accountTransport interface {
	IsLoggedIn() bool
	GetJoinedGroups(context.Context) ([]*types.GroupInfo, error)
	GetGroupInfo(context.Context, types.JID) (*types.GroupInfo, error)
	CreateGroup(context.Context, whatsmeow.ReqCreateGroup) (*types.GroupInfo, error)
	UpdateGroupParticipants(context.Context, types.JID, []types.JID, whatsmeow.ParticipantChange) ([]types.GroupParticipant, error)
	SetGroupName(context.Context, types.JID, string) error
	SetDisappearingTimer(context.Context, types.JID, time.Duration, time.Time) error
	LeaveGroup(context.Context, types.JID) error
	GetProfilePictureInfo(context.Context, types.JID, *whatsmeow.GetProfilePictureParams) (*types.ProfilePictureInfo, error)
	MarkRead(context.Context, []types.MessageID, time.Time, types.JID, types.JID, ...types.ReceiptType) error
	SendChatPresence(context.Context, types.JID, types.ChatPresence, types.ChatPresenceMedia) error
	SendPresence(context.Context, types.Presence) error
	SendAppState(context.Context, appstate.PatchInfo) error
	RejectCall(context.Context, types.JID, string) error
}

type session struct {
	ctx       context.Context
	cancel    context.CancelFunc
	dir       string
	emit      func(any)
	db        *sql.DB
	client    *whatsmeow.Client
	transport accountTransport
	messages  *messageService
	wg        sync.WaitGroup
	active    atomic.Bool
	loggedOut chan struct{}
	calls     sync.Map
	refresh   chan struct{}
}

func openSession(parent context.Context, dir string, emit func(any)) (*session, error) {
	source := url.URL{Scheme: "file", Path: filepath.Join(dir, "whatsapp.db"), RawQuery: "_foreign_keys=on&_journal_mode=WAL&_busy_timeout=5000"}
	db, err := sql.Open("sqlite3", source.String())
	if err != nil {
		return nil, err
	}
	devices := sqlstore.NewWithDB(db, "sqlite3", nil)
	if err = devices.Upgrade(parent); err != nil {
		db.Close()
		return nil, err
	}
	device, err := devices.GetFirstDevice(parent)
	if err != nil {
		db.Close()
		return nil, err
	}
	ctx, cancel := context.WithCancel(parent)
	client := whatsmeow.NewClient(device, nil)
	client.BackgroundEventCtx = ctx
	s := &session{ctx: ctx, cancel: cancel, dir: dir, db: db, client: client, transport: client,
		emit: emit, loggedOut: make(chan struct{}, 1), refresh: make(chan struct{}, 1)}
	s.messages, err = newMessageService(client, dir, emit)
	if err != nil {
		cancel()
		db.Close()
		return nil, err
	}
	client.AddEventHandler(s.handleEvent)
	return s, nil
}

func (s *session) close() {
	s.cancel()
	s.client.RemoveEventHandlers()
	s.client.Disconnect()
	s.wg.Wait()
	s.messages.saveTimers()
	s.db.Close()
}

func (s *session) connection(state, text string) {
	e := event{"type": "connection", "state": state, "text": text}
	if state == "online" {
		e["self"] = s.client.Store.GetJID().ToNonAD().String()
	}
	s.emit(e)
}

func (s *session) connect() {
	s.connection("connecting", "")
	var qr <-chan whatsmeow.QRChannelItem
	var err error
	if s.client.Store.ID == nil {
		qr, err = s.client.GetQRChannel(s.ctx)
	} else {
		s.client.InitialAutoReconnect = true
	}
	if err == nil {
		err = s.client.ConnectContext(s.ctx)
	}
	if err != nil && s.ctx.Err() == nil {
		s.connection("offline", "Cannot connect to WhatsApp. Check the network and retry.")
		return
	}
	for qr != nil {
		select {
		case <-s.ctx.Done():
			return
		case item, ok := <-qr:
			if !ok {
				return
			}
			switch item.Event {
			case whatsmeow.QRChannelEventCode:
				s.connection("qr", item.Code)
			case whatsmeow.QRChannelSuccess.Event:
				return
			case whatsmeow.QRChannelTimeout.Event:
				s.connection("offline", "Pairing code expired. Reconnect for a new code.")
			default:
				s.connection("offline", "Pairing failed. Reconnect and scan the code using Linked devices.")
			}
		}
	}
}

// Sequential sends preserve order within a chat. A slow upload must not
// block a download, an incoming call, or a request to quit.
func (s *session) workers(n, capacity int, timeout time.Duration) chan Request {
	jobs := make(chan Request, capacity)
	for range n {
		s.wg.Go(func() {
			for {
				select {
				case <-s.ctx.Done():
					return
				case r := <-jobs:
					if s.ctx.Err() != nil {
						return
					}
					ctx, cancel := context.WithTimeout(s.ctx, timeout)
					err := s.handle(ctx, r)
					cancel()
					if err != nil && s.ctx.Err() == nil {
						s.emit(failure(r.Request, err))
					}
				}
			}
		})
	}
	return jobs
}

func (s *session) serve(commands <-chan Request) string {
	s.messages.emitTimers()
	s.cachedSettings()
	sends := s.workers(1, 64, 3*time.Minute)
	downloads := s.workers(1, 16, 3*time.Minute)
	updates := s.workers(1, 128, 12*time.Second)
	avatars := s.workers(2, 128, 10*time.Second)
	s.wg.Go(s.refreshContacts)
	s.wg.Go(s.connect)
	for {
		select {
		case <-s.ctx.Done():
			return ""
		case <-s.loggedOut:
			return "loggedOut"
		case r, ok := <-commands:
			if !ok {
				return ""
			}
			queue := updates
			switch r.Type {
			case "reconnect":
				return "reconnect"
			case "logout":
				ctx, cancel := context.WithTimeout(s.ctx, 15*time.Second)
				err := s.client.Logout(ctx)
				cancel()
				if err == nil {
					return "loggedOut"
				}
				s.emit(failure(r.Request, errors.New("Unable to unlink. Reconnect or unlink this device on your phone.")))
				continue
			case "presence":
				s.active.Store(r.Active)
			case "download":
				queue = downloads
			case "send", "edit", "delete", "react", "forward", "poll", "vote", "createGroup", "groupAction", "timer":
				queue = sends
			case "avatar":
				queue = avatars
			}
			select {
			case queue <- r:
			default:
				if r.Type != "avatar" && r.Type != "typing" {
					s.emit(failure(r.Request, errors.New("Too many pending requests. Try again shortly.")))
				}
			}
		}
	}
}

func (s *session) presence(ctx context.Context) {
	if !s.transport.IsLoggedIn() {
		return
	}
	state := types.PresenceUnavailable
	if s.active.Load() {
		state = types.PresenceAvailable
	}
	_ = s.transport.SendPresence(ctx, state)
}

func (s *session) handle(ctx context.Context, r Request) error {
	if !s.transport.IsLoggedIn() && r.Type != "presence" && r.Type != "typing" && r.Type != "avatar" {
		return errors.New("Reconnect before continuing")
	}
	switch r.Type {
	case "presence":
		s.presence(ctx)
		return nil
	case "archive", "pin", "mute", "star", "markRead":
		return s.changeSetting(ctx, r)
	case "send", "edit", "delete", "react", "forward", "poll", "vote", "download":
		return s.messages.handle(ctx, r)
	case "createGroup":
		return s.createGroup(ctx, r)
	case "groupAction":
		return s.groupAction(ctx, r)
	case "timer":
		return s.changeTimer(ctx, r)
	case "rejectCall":
		return s.rejectCall(ctx, r)
	case "avatar", "members", "read", "typing":
		chat, err := parseJID(r.Chat)
		if err != nil {
			return err
		}
		switch r.Type {
		case "avatar":
			s.emit(event{"type": "avatar", "chat": r.Chat, "path": s.avatar(ctx, chat)})
			return nil
		case "members":
			return s.members(ctx, chat)
		case "read":
			if len(r.IDs) == 0 {
				return errors.New("Missing message IDs for read receipts")
			}
			var sender types.JID
			if !isPerson(chat) {
				sender, err = s.messages.participant(ctx, chat, r.Sender)
				if err != nil || !isPerson(sender) {
					return errors.New("Missing sender for read receipts")
				}
			}
			return s.transport.MarkRead(ctx, r.IDs, time.Now(), chat, sender)
		case "typing":
			if !s.transport.IsLoggedIn() || chat == types.StatusBroadcastJID {
				return nil
			}
			state := types.ChatPresencePaused
			if r.Active {
				state = types.ChatPresenceComposing
			}
			return s.transport.SendChatPresence(ctx, chat, state, types.ChatPresenceMediaText)
		}
	}
	return errors.New("Unknown WhatsApp command")
}
