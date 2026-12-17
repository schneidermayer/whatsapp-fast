package main

import (
	"fmt"
	"net/url"
	"regexp"
	"strings"

	"go.mau.fi/whatsmeow/proto/waE2E"
)

type card struct {
	Title  string `json:"title"`
	Detail string `json:"detail,omitempty"`
	URL    string `json:"url,omitempty"`
	Phone  string `json:"phone,omitempty"`
}

var contactNumber = regexp.MustCompile(`(?im)^(?:item[0-9]+\.)?tel;[^:\r\n]*?\bwaid=([1-9][0-9]{4,14})[;:]`)

// Use the visible link and the sender's preview. Never fetch a remote page
// in the background or use a hidden destination supplied in the metadata.
func messageCard(msg *waE2E.Message) *card {
	if x := msg.GetExtendedTextMessage(); x != nil && x.GetTitle() != "" {
		link := x.GetMatchedText()
		u, err := url.Parse(link)
		if err == nil && (u.Scheme == "http" || u.Scheme == "https") && u.Hostname() != "" && u.User == nil &&
			strings.Contains(x.GetText(), link) && len(link) <= 4096 && len(x.GetTitle()) <= 512 {
			return &card{Title: x.GetTitle(), URL: link, Detail: u.Hostname()}
		}
	}
	if x := msg.GetLocationMessage(); x != nil && x.DegreesLatitude != nil && x.DegreesLongitude != nil {
		lat, lon := x.GetDegreesLatitude(), x.GetDegreesLongitude()
		if lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180 {
			position := fmt.Sprintf("%.6f,%.6f", lat, lon)
			return &card{Title: "Open in Maps", URL: "https://maps.apple.com/?ll=" + position, Detail: position}
		}
	}
	if x := msg.GetContactMessage(); x != nil {
		if match := contactNumber.FindStringSubmatch(x.GetVcard()); match != nil {
			return &card{Title: "Message +" + match[1], Phone: match[1]}
		}
	}
	return nil
}
