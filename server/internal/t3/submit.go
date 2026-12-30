package t3

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"unicode/utf16"

	"github.com/andreyvit/automation/server/internal/bridge"
)

var (
	uploadPath   = regexp.MustCompile(`^/api/attachments/upload/[\w-]+\.[\w-]+$`)
	attachmentID = regexp.MustCompile(`^[\w-]{1,128}$`)
)

func (c *Client) upload(ctx context.Context, ws *socket, photo bridge.Photo) (object, error) {
	attachment := object{"type": "image", "name": photo.Name, "mimeType": photo.MIME, "sizeBytes": len(photo.Data)}
	var slot struct{ AttachmentID, RelativeURL string }
	if err := ws.call(ctx, "attachments.createUploadUrl", attachment, &slot); err != nil {
		return nil, err
	}
	if !uploadPath.MatchString(slot.RelativeURL) || !attachmentID.MatchString(slot.AttachmentID) {
		return nil, ErrProtocol
	}
	if err := c.request(ctx, "POST", slot.RelativeURL, bytes.NewReader(photo.Data), photo.MIME, "", "", nil); err != nil {
		return nil, err
	}
	attachment["id"] = slot.AttachmentID
	return attachment, nil
}

// Submit accepts the same immutable message ID on every retry. A dispatch
// receipt carries a sequence only. Resolve the actual run from userMessageId
// before uploading (lost receipt) and after commit (including server replay).
func (c *Client) Submit(ctx context.Context, msg bridge.Message) (string, error) {
	if strings.TrimSpace(msg.ID) == "" || strings.TrimSpace(msg.Thread) == "" ||
		(strings.TrimSpace(msg.Text) == "" && len(msg.Photos) == 0) ||
		len(msg.Photos) > 100 || len(utf16.Encode([]rune(msg.Text))) > 120_000 {
		return "", fmt.Errorf("%w: invalid message", ErrRejected)
	}
	total := 0
	for _, p := range msg.Photos {
		total += len(p.Data)
		if len(p.Data) == 0 || len(p.Data) > 10<<20 || total > 80<<20 ||
			strings.TrimSpace(p.Name) == "" || len(utf16.Encode([]rune(p.Name))) > 255 {
			return "", fmt.Errorf("%w: invalid photo", ErrRejected)
		}
		switch p.MIME {
		case "image/jpeg", "image/png", "image/webp", "image/gif":
		default:
			return "", fmt.Errorf("%w: invalid photo type", ErrRejected)
		}
	}
	ws, err := c.connect(ctx)
	if err != nil {
		return "", err
	}
	defer ws.CloseNow()
	// Keep chat identifiers out of the thread and T3 command logs.
	key := bridge.CommandKey(msg.ID)
	lookup := func() (string, error) {
		fields := []string{"runs"}
		if msg.Steer {
			fields = append(fields, "turnItems", "messages")
		}
		p, err := ws.projection(ctx, msg.Thread, fields...)
		if err != nil {
			return "", err
		}
		if msg.Steer {
			// T3 parks early steers until the active provider is ready.
			for _, r := range p.Runs {
				if r.ThreadID == msg.Thread && r.UserMessageID == key && r.SteerWhenReadyRunID != "" && r.Status == "queued" {
					return r.SteerWhenReadyRunID, nil
				}
			}
			// Steers have their own message ID but do not replace run.userMessageId.
			for _, item := range p.TurnItems {
				if item.Type == "user_message" && item.ThreadID == msg.Thread && item.MessageID == key && item.RunID != "" {
					return item.RunID, nil
				}
			}
			for _, m := range p.Messages {
				if m.Role == "user" && m.ThreadID == msg.Thread && m.ID == key && m.RunID != "" {
					return m.RunID, nil
				}
			}
		}
		var id string
		for _, r := range p.Runs {
			if r.ID == "" || r.ThreadID != msg.Thread || r.UserMessageID == "" {
				return "", ErrProtocol
			}
			if r.UserMessageID == key {
				if id != "" {
					return "", ErrProtocol
				}
				id = r.ID
			}
		}
		return id, nil
	}
	// Text steers go straight to T3. Its command receipt deduplicates retries.
	if !msg.Steer || len(msg.Photos) > 0 {
		if id, err := lookup(); id != "" || err != nil {
			return id, err
		}
	}
	attachments := make([]object, 0, len(msg.Photos))
	for _, photo := range msg.Photos {
		a, err := c.upload(ctx, ws, photo)
		if err != nil {
			return "", err
		}
		attachments = append(attachments, a)
	}
	var receipt struct{ Sequence *int64 }
	command := object{
		"type": "message.dispatch", "threadId": msg.Thread, "commandId": key, "messageId": key,
		"createdBy": "user", "creationSource": "server", "dispatchMode": object{"type": "queue_after_active"}, "explicitQueue": true,
		"text": msg.Text, "attachments": attachments,
	}
	if msg.Steer {
		command["text"] = compactHeader(msg.Text, func() bool { return ws.voiceSkill(ctx) })
		delete(command, "explicitQueue")
		command["creationSource"] = "mobile"
		command["dispatchMode"] = object{"type": "start_immediately"}
		command["deliveryIntent"] = "steer"
	}
	err = ws.call(ctx, "orchestration.dispatchCommand", command, &receipt)
	if err != nil {
		if msg.Steer && errors.Is(err, ErrRejected) {
			return "", fmt.Errorf("%w: %w", bridge.ErrDispatchRejected, err)
		}
		return "", err
	}
	if receipt.Sequence == nil || *receipt.Sequence < 0 || (msg.Steer && *receipt.Sequence == 0) {
		return "", ErrProtocol
	}
	id, err := lookup()
	if err == nil && id == "" {
		err = fmt.Errorf("%w: accepted message has no run", ErrProtocol)
	}
	if msg.Steer && err != nil {
		return "", fmt.Errorf("%w: %w", bridge.ErrAcceptedWithoutRun, err)
	}
	return id, err
}
