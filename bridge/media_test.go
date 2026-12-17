package main

import (
	"bytes"
	"image"
	"image/png"
	"os"
	"path/filepath"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestEmbeddedMediaPreviews(t *testing.T) {
	s, _ := messagesForTest(t)
	peer, _ := parseJID(peerJID)
	evt := &events.Message{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: peer, Sender: peer}, ID: "image", Timestamp: time.Now()}}
	var data bytes.Buffer
	if err := png.Encode(&data, image.NewRGBA(image.Rect(0, 0, 56, 32))); err != nil {
		t.Fatal(err)
	}
	for _, frame := range []*waE2E.Message{
		{ImageMessage: &waE2E.ImageMessage{JPEGThumbnail: data.Bytes()}},
		{VideoMessage: &waE2E.VideoMessage{JPEGThumbnail: data.Bytes(), Seconds: new(uint32(32))}},
		{PtvMessage: &waE2E.VideoMessage{JPEGThumbnail: data.Bytes(), Seconds: new(uint32(32))}},
		{StickerMessage: &waE2E.StickerMessage{PngThumbnail: data.Bytes()}},
		{DocumentMessage: &waE2E.DocumentMessage{JPEGThumbnail: data.Bytes()}},
	} {
		evt.Message = frame
		m := s.convert(evt, true).(*Message)
		if !bytes.Equal(m.Thumbnail, data.Bytes()) || m.Kind == "video" && m.Seconds != 32 {
			t.Fatal("missing preview", m.Kind)
		}
		evt.IsViewOnce = true
		if m = s.convert(evt, false).(*Message); m.Thumbnail != nil || m.Ref != "" {
			t.Fatal("retained view-once preview")
		}
		evt.IsViewOnce = false
	}
	var huge bytes.Buffer
	if err := png.Encode(&huge, image.NewRGBA(image.Rect(0, 0, 1025, 1))); err != nil {
		t.Fatal(err)
	}
	for _, bad := range [][]byte{huge.Bytes(), append(data.Bytes(), make([]byte, 25<<10)...), []byte("invalid")} {
		evt.Message = &waE2E.Message{ImageMessage: &waE2E.ImageMessage{JPEGThumbnail: bad}}
		if s.convert(evt, true).(*Message).Thumbnail != nil {
			t.Fatal("accepted oversized or invalid thumbnail")
		}
	}
}

func TestVoiceMessageMetadata(t *testing.T) {
	s, f := messagesForTest(t)
	path := filepath.Join(t.TempDir(), "sample.ogg")
	if err := os.WriteFile(path, []byte("synthetic"), 0600); err != nil {
		t.Fatal(err)
	}
	wave := bytes.Repeat([]byte{20, 45, 80, 65}, 16)
	voice := f.send(t, s, Request{Type: "send", Chat: peerJID, Kind: "voice", Path: path, Seconds: 65, Waveform: wave})
	if voice.Kind != "voice" || voice.Seconds != 65 || !bytes.Equal(voice.Waveform, wave) ||
		f.sent.AudioMessage.GetMimetype() != "audio/ogg; codecs=opus" || !f.sent.AudioMessage.GetPTT() {
		t.Fatal(voice)
	}
	forward := f.send(t, s, Request{Type: "forward", Chat: groupJID, Message: voice})
	if forward.Kind != "voice" || forward.Seconds != 65 || !forward.Forwarded {
		t.Fatal(forward)
	}
}

func TestAutomaticDownloadLimits(t *testing.T) {
	s, f := messagesForTest(t)
	path := filepath.Join(t.TempDir(), "image.jpg")
	if err := os.WriteFile(path, []byte("photo"), 0600); err != nil {
		t.Fatal(err)
	}
	photo := f.send(t, s, Request{Type: "send", Chat: peerJID, Kind: "image", Path: path})
	r := Request{Type: "download", Chat: peerJID, Kind: "preview", Message: photo}
	photo.Expires = time.Now().Unix() + 120
	if err := s.handle(t.Context(), r); err == nil {
		t.Fatal("auto-downloaded a disappearing photo")
	}
	photo.Expires = 0
	f.uploaded = make([]byte, maxPreviewSize+1024)
	if err := s.handle(t.Context(), r); err == nil {
		t.Fatal("accepted incorrect file length")
	}
	if files, err := os.ReadDir(s.mediaDir); err != nil || len(files) > 0 {
		t.Fatal("left a partial automatic download")
	}
	f.uploaded = []byte("photo")
	if err := s.handle(t.Context(), r); err != nil {
		t.Fatal(err)
	}
}
