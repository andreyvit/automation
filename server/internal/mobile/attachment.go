package mobile

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"image/jpeg"
	"strings"

	"github.com/andreyvit/automation/server/internal/bridge"
)

const maxJPEG = 4 << 20

// JSONEncoder can escape every slash in standard base64. Allow the worst
// case plus the existing text envelope, then enforce the decoded limits.
var maxMessageBody = int64(1<<20 + 2*base64.StdEncoding.EncodedLen(maxJPEG))

type messageJPEG []byte

func (p *messageJPEG) UnmarshalJSON(raw []byte) error {
	invalid := errors.New("invalid image")
	var s string
	if *p != nil || json.Unmarshal(raw, &s) != nil || s == "" || len(s) > base64.StdEncoding.EncodedLen(maxJPEG) || strings.ContainsAny(s, "\r\n") {
		return invalid
	}
	b, err := base64.StdEncoding.Strict().DecodeString(s)
	if err != nil || len(b) > maxJPEG || !bytes.HasSuffix(b, []byte{0xff, 0xd9}) {
		return invalid
	}
	cfg, err := jpeg.DecodeConfig(bytes.NewReader(b))
	if err != nil || cfg.Width <= 0 || cfg.Height <= 0 || int64(cfg.Width)*int64(cfg.Height) > 16_000_000 {
		return invalid
	}
	// DecodeConfig alone accepts truncated scans.
	if _, err = jpeg.Decode(bytes.NewReader(b)); err != nil {
		return invalid
	}
	*p = b
	return nil
}

func (p messageJPEG) photos() []bridge.Photo {
	if p == nil {
		return nil
	}
	return []bridge.Photo{{Name: "photo.jpg", MIME: "image/jpeg", Data: p}}
}
