package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
)

type attachment interface {
	whatsmeow.DownloadableMessage
	GetFileLength() uint64
	GetMimetype() string
	GetMediaKeyTimestamp() int64
	GetURL() string
}

// Persist only the metadata needed to stream an attachment later. In particular,
// do not include thumbnails, quoted messages, contact lists or sender metadata
// from the original message when forwarding it into a different conversation.
type mediaMetadata struct {
	URL, DirectPath, MIME  string
	Key, SHA, EncryptedSHA []byte
	Length                 uint64
	Timestamp              int64
	Width, Height, Seconds uint32
	PTT, Animated          bool
}

func attachmentFor(m *waE2E.Message) attachment {
	switch {
	case m.ImageMessage != nil:
		return m.ImageMessage
	case m.VideoMessage != nil:
		return m.VideoMessage
	case m.PtvMessage != nil:
		return m.PtvMessage
	case m.DocumentMessage != nil:
		return m.DocumentMessage
	case m.AudioMessage != nil:
		return m.AudioMessage
	case m.StickerMessage != nil:
		return m.StickerMessage
	}
	return nil
}

// Embedded previews live only on the local message, outside the reference
// used to build forwards and replies. View-once frames never reach this path.
func (m *Message) previewMedia(msg *waE2E.Message) {
	var data []byte
	switch m.Kind {
	case "image":
		data = msg.ImageMessage.GetJPEGThumbnail()
	case "video":
		video := msg.VideoMessage
		if video == nil {
			video = msg.PtvMessage
		}
		m.Seconds = video.GetSeconds()
		data = video.GetJPEGThumbnail()
	case "sticker":
		data = msg.StickerMessage.GetPngThumbnail()
	case "document":
		data = msg.DocumentMessage.GetJPEGThumbnail()
	case "voice", "audio":
		m.Seconds = msg.AudioMessage.GetSeconds()
		if wave := msg.AudioMessage.GetWaveform(); len(wave) <= 128 {
			m.Waveform = wave
		}
	}
	if len(data) == 0 || len(data) > 24<<10 {
		return
	}
	if cfg, _, err := image.DecodeConfig(bytes.NewReader(data)); err == nil && cfg.Width <= 1024 && cfg.Height <= 1024 {
		m.Thumbnail = data
	}
}

func mediaReference(m *waE2E.Message, kind string) string {
	if kind == "text" || kind == "unsupported" {
		return ""
	}
	a := attachmentFor(m)
	if a == nil || a.GetDirectPath() == "" {
		return ""
	}
	meta := mediaMetadata{
		URL: a.GetURL(), DirectPath: a.GetDirectPath(), Key: a.GetMediaKey(), SHA: a.GetFileSHA256(), EncryptedSHA: a.GetFileEncSHA256(),
		Length: a.GetFileLength(), MIME: a.GetMimetype(), Timestamp: a.GetMediaKeyTimestamp(),
	}
	switch x := a.(type) {
	case *waE2E.ImageMessage:
		meta.Width, meta.Height = x.GetWidth(), x.GetHeight()
	case *waE2E.VideoMessage:
		meta.Width, meta.Height, meta.Seconds, meta.Animated = x.GetWidth(), x.GetHeight(), x.GetSeconds(), x.GetGifPlayback()
	case *waE2E.AudioMessage:
		meta.Seconds, meta.PTT = x.GetSeconds(), x.GetPTT()
	case *waE2E.StickerMessage:
		meta.Width, meta.Height, meta.Animated = x.GetWidth(), x.GetHeight(), x.GetIsAnimated()
	}
	data, _ := json.Marshal(meta)
	return string(data)
}

const maxAttachmentSize = 2_000_000_000

func (m *Message) attachment(ci *waE2E.ContextInfo) (*waE2E.Message, error) {
	var meta mediaMetadata
	if json.Unmarshal([]byte(m.Ref), &meta) != nil || !strings.HasPrefix(meta.DirectPath, "/") ||
		len(meta.Key) != 32 || len(meta.SHA) != 32 || len(meta.EncryptedSHA) != 32 {
		return nil, errors.New("Attachment is unavailable. Try opening it on your phone.")
	}
	if meta.Length > maxAttachmentSize {
		return nil, errors.New("Attachments must be 2 GB or smaller")
	}
	return meta.message(m.Kind, m.Text, m.Filename, ci)
}

func (a *mediaMetadata) message(kind, caption, name string, ci *waE2E.ContextInfo) (*waE2E.Message, error) {
	m := &waE2E.Message{}
	switch kind {
	case "image":
		m.ImageMessage = &waE2E.ImageMessage{
			URL: &a.URL, DirectPath: &a.DirectPath, MediaKey: a.Key, FileSHA256: a.SHA, FileEncSHA256: a.EncryptedSHA,
			FileLength: &a.Length, Mimetype: &a.MIME, MediaKeyTimestamp: &a.Timestamp, Width: &a.Width, Height: &a.Height,
			Caption: &caption, ContextInfo: ci,
		}
	case "video":
		m.VideoMessage = &waE2E.VideoMessage{
			URL: &a.URL, DirectPath: &a.DirectPath, MediaKey: a.Key, FileSHA256: a.SHA, FileEncSHA256: a.EncryptedSHA,
			FileLength: &a.Length, Mimetype: &a.MIME, MediaKeyTimestamp: &a.Timestamp, Width: &a.Width, Height: &a.Height,
			Seconds: &a.Seconds, GifPlayback: &a.Animated, Caption: &caption, ContextInfo: ci,
		}
	case "audio", "voice":
		m.AudioMessage = &waE2E.AudioMessage{
			URL: &a.URL, DirectPath: &a.DirectPath, MediaKey: a.Key, FileSHA256: a.SHA, FileEncSHA256: a.EncryptedSHA,
			FileLength: &a.Length, Mimetype: &a.MIME, MediaKeyTimestamp: &a.Timestamp,
			Seconds: &a.Seconds, PTT: &a.PTT, Caption: &caption, ContextInfo: ci,
		}
	case "document":
		m.DocumentMessage = &waE2E.DocumentMessage{
			URL: &a.URL, DirectPath: &a.DirectPath, MediaKey: a.Key, FileSHA256: a.SHA, FileEncSHA256: a.EncryptedSHA,
			FileLength: &a.Length, Mimetype: &a.MIME, MediaKeyTimestamp: &a.Timestamp,
			FileName: &name, Title: &name, Caption: &caption, ContextInfo: ci,
		}
	case "sticker":
		m.StickerMessage = &waE2E.StickerMessage{
			URL: &a.URL, DirectPath: &a.DirectPath, MediaKey: a.Key, FileSHA256: a.SHA, FileEncSHA256: a.EncryptedSHA,
			FileLength: &a.Length, Mimetype: &a.MIME, MediaKeyTimestamp: &a.Timestamp, Width: &a.Width, Height: &a.Height,
			IsAnimated: &a.Animated, ContextInfo: ci,
		}
	default:
		return nil, errors.New("Unsupported attachment type")
	}
	return m, nil
}

func (s *messageService) upload(ctx context.Context, r Request, ci *waE2E.ContextInfo) (*waE2E.Message, error) {
	mediaType := map[string]whatsmeow.MediaType{"image": whatsmeow.MediaImage, "video": whatsmeow.MediaVideo,
		"audio": whatsmeow.MediaAudio, "voice": whatsmeow.MediaAudio, "document": whatsmeow.MediaDocument, "sticker": whatsmeow.MediaImage}[r.Kind]
	if mediaType == "" || !filepath.IsAbs(r.Path) {
		return nil, errors.New("Choose a local attachment")
	}
	info, err := os.Stat(r.Path)
	if err != nil || !info.Mode().IsRegular() {
		return nil, errors.New("Choose a regular file")
	}
	if info.Size() == 0 || info.Size() > maxAttachmentSize {
		return nil, errors.New("Choose a non-empty attachment up to 2 GB")
	}
	file, err := os.Open(r.Path)
	if err != nil {
		return nil, errors.New("Cannot open the attachment")
	}
	defer file.Close()
	mimeType := mime.TypeByExtension(filepath.Ext(r.Path))
	if mimeType == "" {
		var header [512]byte
		n, _ := file.ReadAt(header[:], 0)
		mimeType = http.DetectContentType(header[:n])
	}
	if strings.EqualFold(filepath.Ext(r.Path), ".m4a") {
		mimeType = "audio/mp4"
	}
	if r.Kind == "voice" {
		if !strings.EqualFold(filepath.Ext(r.Path), ".ogg") && !strings.EqualFold(filepath.Ext(r.Path), ".opus") {
			return nil, errors.New("Voice notes require Opus audio")
		}
		mimeType = "audio/ogg; codecs=opus"
	}
	up, err := s.transport.UploadReader(ctx, io.LimitReader(file, maxAttachmentSize+1), nil, mediaType)
	if err != nil || up.FileLength > maxAttachmentSize {
		return nil, errors.New("Could not upload the attachment")
	}
	meta := mediaMetadata{URL: up.URL, DirectPath: up.DirectPath, Key: up.MediaKey, SHA: up.FileSHA256, EncryptedSHA: up.FileEncSHA256,
		Length: up.FileLength, Timestamp: time.Now().Unix(), MIME: mimeType, PTT: r.Kind == "voice"}
	if r.Kind == "image" {
		// Read only the header, never allocate a decoded full-size photo.
		if cfg, _, err := image.DecodeConfig(io.NewSectionReader(file, 0, 2<<20)); err == nil {
			meta.Width, meta.Height = uint32(cfg.Width), uint32(cfg.Height)
		}
	}
	msg, err := meta.message(r.Kind, r.Text, filepath.Base(r.Path), ci)
	if err != nil {
		return nil, err
	}
	if msg.VideoMessage != nil {
		msg.VideoMessage.StreamingSidecar = up.StreamingSidecar
	}
	if r.Kind == "voice" {
		msg.AudioMessage.Seconds = &r.Seconds
		if len(r.Waveform) <= 128 {
			msg.AudioMessage.Waveform = r.Waveform
		}
	}
	if r.Kind == "document" && r.Text != "" {
		msg = &waE2E.Message{DocumentWithCaptionMessage: &waE2E.FutureProofMessage{Message: msg}}
	}
	return msg, nil
}

// Never use a sender-supplied filename for a local path. Restrict extensions
// to previewable types, leaving unknown documents as opaque data.
func cacheExtension(mimeType string) string {
	mt, _, _ := mime.ParseMediaType(mimeType)
	switch mt {
	case "image/jpeg":
		return ".jpg"
	case "image/png":
		return ".png"
	case "image/heic":
		return ".heic"
	case "image/webp":
		return ".webp"
	case "image/gif":
		return ".gif"
	case "video/mp4":
		return ".mp4"
	case "video/quicktime":
		return ".mov"
	case "audio/ogg", "audio/opus":
		return ".ogg"
	case "audio/mpeg":
		return ".mp3"
	case "audio/wav", "audio/x-wav":
		return ".wav"
	case "audio/mp4", "audio/x-m4a":
		return ".m4a"
	case "audio/aac":
		return ".aac"
	case "application/pdf":
		return ".pdf"
	case "text/plain":
		return ".txt"
	}
	return ".bin"
}

const maxPreviewSize = 512 << 10

// Bound automatic downloads even if the declared length is incorrect.
type previewFile struct{ whatsmeow.File }

func (f previewFile) Write(p []byte) (int, error) {
	offset, err := f.Seek(0, io.SeekCurrent)
	if err != nil || offset+int64(len(p)) > maxPreviewSize+26 { // AES padding and MAC
		return 0, errors.New("Photo preview is too large")
	}
	return f.File.Write(p)
}

func (s *messageService) download(ctx context.Context, r Request) error {
	m := r.Message
	msg, err := m.attachment(nil)
	if err != nil {
		return err
	}
	a := attachmentFor(msg)
	auto := r.Kind == "preview"
	if auto && (m.Expires != 0 || m.Kind != "image" && m.Kind != "sticker" || a.GetFileLength() == 0 || a.GetFileLength() > maxPreviewSize) {
		return errors.New("Open the attachment to download it")
	}
	file, err := os.CreateTemp(s.mediaDir, "attachment-*"+cacheExtension(a.GetMimetype()))
	if err != nil {
		return errors.New("Could not create an attachment file")
	}
	var dst whatsmeow.File = file
	if auto {
		dst = previewFile{file}
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 15*time.Second)
		defer cancel()
	}
	err = s.transport.DownloadToFile(ctx, a, dst)
	closeErr := file.Close()
	if err != nil || closeErr != nil || ctx.Err() != nil || m.expired() {
		os.Remove(file.Name())
		return errors.New("Could not download the attachment. It may have expired.")
	}
	s.emit(event{"type": "media", "request": r.Request, "chat": m.Chat, "id": m.ID, "path": file.Name()})
	return nil
}
