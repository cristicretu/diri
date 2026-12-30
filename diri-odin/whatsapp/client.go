package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"
)

const (
	MaxUploadBytes = 100 * 1024 * 1024 // WhatsApp document size ceiling (~100 MB)
)

type PairedMeta struct {
	JID      string `json:"jid"`
	Phone    string `json:"phone"`
	Name     string `json:"name"`
	PairedAt int64  `json:"paired_at"`
}

type IncomingEvent struct {
	EventType   string `json:"event_type"`
	ChatJID     string `json:"chat_jid"`
	ChatName    string `json:"chat_name"`
	SenderJID   string `json:"sender_jid"`
	SenderName  string `json:"sender_name"`
	MessageID   string `json:"message_id"`
	Text        string `json:"text"`
	MediaType   string `json:"media_type,omitempty"`
	Filename    string `json:"filename,omitempty"`
	TimestampMs int64  `json:"timestamp_ms"`
	IsGroup     bool   `json:"is_group"`
	IsFromMe    bool   `json:"is_from_me,omitempty"`
	IsSelfChat  bool   `json:"is_self_chat,omitempty"`
	MentionedMe bool   `json:"mentioned_me,omitempty"`
}

type WAClient struct {
	dataDir   string
	container *sqlstore.Container
	wa        *whatsmeow.Client
	msgStore  *MessageStore
	limiter   *SendLimiter
	echo      *EchoTracker

	mu          sync.RWMutex
	connected   bool
	loggedOut   bool
	onIncoming  func(IncomingEvent)
}

func initDeviceProps() {
	store.DeviceProps.Os = proto.String("Diri")
}

func pairedMetaPath(dataDir string) string {
	return filepath.Join(dataDir, "paired.json")
}

func sessionDBPath(dataDir string) string {
	return filepath.Join(dataDir, "session.db")
}

func messagesDBPath(dataDir string) string {
	return filepath.Join(dataDir, "messages.db")
}

func mediaDirPath(dataDir string) string {
	return filepath.Join(dataDir, "media")
}

func ReadPairedMeta(dataDir string) (*PairedMeta, bool) {
	b, err := os.ReadFile(pairedMetaPath(dataDir))
	if err != nil {
		return nil, false
	}
	var m PairedMeta
	if err := json.Unmarshal(b, &m); err != nil || m.JID == "" {
		return nil, false
	}
	return &m, true
}

func writePairedMeta(dataDir string, m PairedMeta) error {
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return err
	}
	b, err := json.Marshal(m)
	if err != nil {
		return err
	}
	tmp := pairedMetaPath(dataDir) + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, pairedMetaPath(dataDir))
}

func openSQLStore(ctx context.Context, dataDir string) (*sqlstore.Container, error) {
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, err
	}
	dbPath := sessionDBPath(dataDir)
	dsn := fmt.Sprintf("file:%s?_pragma=foreign_keys(1)&_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)", dbPath)
	c, err := sqlstore.New(ctx, "sqlite", dsn, waLog.Noop)
	if err != nil {
		return nil, err
	}
	_ = os.Chmod(dbPath, 0o600)
	return c, nil
}

func NewWAClient(ctx context.Context, dataDir string, onIncoming func(IncomingEvent)) (*WAClient, error) {
	initDeviceProps()
	container, err := openSQLStore(ctx, dataDir)
	if err != nil {
		return nil, fmt.Errorf("open session store: %w", err)
	}
	dev, err := container.GetFirstDevice(ctx)
	if err != nil {
		_ = container.Close()
		return nil, fmt.Errorf("load device: %w", err)
	}
	msgStore, err := OpenMessageStore(messagesDBPath(dataDir))
	if err != nil {
		_ = container.Close()
		return nil, fmt.Errorf("open message store: %w", err)
	}
	wa := whatsmeow.NewClient(dev, waLog.Noop)
	c := &WAClient{
		dataDir:    dataDir,
		container:  container,
		wa:         wa,
		msgStore:   msgStore,
		limiter:    NewSendLimiter(),
		echo:       NewEchoTracker(),
		onIncoming: onIncoming,
	}
	if dev.ID != nil {
		jid := dev.ID.ToNonAD().String()
		if wiped, _ := msgStore.EnsureOwner(jid); wiped {
			_ = os.RemoveAll(mediaDirPath(dataDir))
		}
	}
	wa.AddEventHandler(c.handleEvent)
	return c, nil
}

func (c *WAClient) IsPaired() bool {
	if c == nil {
		return false
	}
	c.mu.RLock()
	loggedOut := c.loggedOut
	c.mu.RUnlock()
	if loggedOut {
		return false
	}
	return c.wa != nil && c.wa.Store != nil && c.wa.Store.ID != nil
}

func (c *WAClient) wipeAccountData(ctx context.Context) {
	if c == nil {
		return
	}
	_ = os.Remove(pairedMetaPath(c.dataDir))
	if c.msgStore != nil {
		_ = c.msgStore.WipeAll()
	}
	_ = os.RemoveAll(mediaDirPath(c.dataDir))
	if c.wa != nil && c.wa.Store != nil && c.wa.Store.ID != nil {
		_ = c.wa.Store.Delete(ctx)
	}
}

func (c *WAClient) ConnectIfPaired(ctx context.Context) error {
	if !c.IsPaired() {
		return errors.New("WhatsApp is not signed in. Open Diri → Settings → MCP servers and scan the QR code.")
	}
	if c.wa.IsConnected() {
		return nil
	}
	if err := c.wa.Connect(); err != nil {
		return err
	}
	c.syncPairedMeta()
	return nil
}

func (c *WAClient) syncPairedMeta() {
	if !c.IsPaired() {
		return
	}
	jid := c.wa.Store.ID.ToNonAD().String()
	if c.msgStore != nil {
		if wiped, _ := c.msgStore.EnsureOwner(jid); wiped {
			_ = os.RemoveAll(mediaDirPath(c.dataDir))
		}
	}
	_ = writePairedMeta(c.dataDir, PairedMeta{
		JID:      jid,
		Phone:    jidPhone(jid),
		Name:     c.wa.Store.PushName,
		PairedAt: time.Now().Unix(),
	})
}

func (c *WAClient) Close() {
	if c == nil {
		return
	}
	if c.wa != nil {
		c.wa.Disconnect()
	}
	if c.msgStore != nil {
		_ = c.msgStore.Close()
	}
	if c.container != nil {
		_ = c.container.Close()
	}
}

func (c *WAClient) handleEvent(evt any) {
	switch v := evt.(type) {
	case *events.Connected:
		c.mu.Lock()
		c.connected = true
		c.loggedOut = false
		c.mu.Unlock()
		c.syncPairedMeta()
		go c.syncContactsSnapshot()

	case *events.Disconnected:
		c.mu.Lock()
		c.connected = false
		c.mu.Unlock()

	case *events.LoggedOut:
		c.mu.Lock()
		c.connected = false
		c.loggedOut = true
		c.mu.Unlock()
		c.wipeAccountData(context.Background())

	case *events.PushName:
		jid := v.JID.ToNonAD().String()
		_ = c.msgStore.UpsertContact(jid, jidPhone(jid), "", v.NewPushName, "")

	case *events.Contact:
		jid := v.JID.ToNonAD().String()
		full := ""
		if v.Action != nil {
			full = v.Action.GetFullName()
		}
		_ = c.msgStore.UpsertContact(jid, jidPhone(jid), full, "", "")

	case *events.HistorySync:
		c.ingestHistorySync(v)

	case *events.Message:
		c.ingestLiveMessage(v)
	}
}

func (c *WAClient) syncContactsSnapshot() {
	if c.wa == nil || c.wa.Store == nil || c.wa.Store.Contacts == nil {
		return
	}
	contacts, err := c.wa.Store.Contacts.GetAllContacts(context.Background())
	if err != nil {
		return
	}
	for jid, info := range contacts {
		s := jid.ToNonAD().String()
		_ = c.msgStore.UpsertContact(s, jidPhone(s), info.FullName, info.PushName, info.BusinessName)
	}
}

func (c *WAClient) ingestHistorySync(evt *events.HistorySync) {
	if evt == nil || evt.Data == nil {
		return
	}
	for _, pn := range evt.Data.GetPushnames() {
		if id := pn.GetID(); id != "" {
			_ = c.msgStore.UpsertContact(id, jidPhone(id), "", pn.GetPushname(), "")
		}
	}
	for _, conv := range evt.Data.GetConversations() {
		chatJID := conv.GetID()
		if chatJID == "" {
			continue
		}
		isGroup := strings.HasSuffix(chatJID, "@g.us")
		chatName := conv.GetDisplayName()
		if chatName == "" {
			chatName = conv.GetName()
		}
		lastTS := int64(conv.GetConversationTimestamp())
		_ = c.msgStore.UpsertChat(chatJID, chatName, isGroup, lastTS, 0)

		for _, hm := range conv.GetMessages() {
			wm := hm.GetMessage()
			if wm == nil || wm.GetKey() == nil || wm.GetMessage() == nil {
				continue
			}
			key := wm.GetKey()
			msgID := key.GetID()
			if msgID == "" {
				continue
			}
			ts := int64(wm.GetMessageTimestamp())
			fromMe := key.GetFromMe()
			senderJID := chatJID
			if p := key.GetParticipant(); p != "" {
				senderJID = p
			} else if fromMe && c.IsPaired() {
				senderJID = c.wa.Store.ID.ToNonAD().String()
			}
			senderName := wm.GetPushName()
			if senderName == "" {
				senderName = c.msgStore.ContactDisplayName(senderJID)
			}
			sm := extractProtoMessage(msgID, chatJID, senderJID, senderName, ts, fromMe, wm.GetMessage())
			if sm.Content == "" && sm.Caption == "" && sm.MediaType == "" {
				continue
			}
			_ = c.msgStore.UpsertMessage(sm)
		}
	}
}

func (c *WAClient) ingestLiveMessage(evt *events.Message) {
	if evt == nil || evt.Message == nil {
		return
	}
	chatJID := evt.Info.Chat.ToNonAD().String()
	senderJID := evt.Info.Sender.ToNonAD().String()
	isGroup := evt.Info.IsGroup
	ts := evt.Info.Timestamp.Unix()
	if ts <= 0 {
		ts = time.Now().Unix()
	}

	if evt.Info.PushName != "" && !evt.Info.IsFromMe {
		_ = c.msgStore.UpsertContact(senderJID, jidPhone(senderJID), "", evt.Info.PushName, "")
	}
	senderName := evt.Info.PushName
	if senderName == "" {
		senderName = c.msgStore.ContactDisplayName(senderJID)
	}

	meJID := ""
	if c.IsPaired() {
		meJID = c.wa.Store.ID.ToNonAD().String()
	}

	chatName := ""
	isSoloGroup := false
	if isGroup {
		if gi, err := c.wa.GetGroupInfo(context.Background(), evt.Info.Chat); err == nil && gi != nil {
			chatName = gi.Name
			if len(gi.Participants) == 1 && meJID != "" && sameWhatsAppUser(gi.Participants[0].JID.ToNonAD().String(), meJID) {
				isSoloGroup = true
			}
		}
	} else if !evt.Info.IsFromMe {
		chatName = senderName
	}

	sm := extractProtoMessage(evt.Info.ID, chatJID, senderJID, senderName, ts, evt.Info.IsFromMe, evt.Message)
	if sm.Content == "" && sm.Caption == "" && sm.MediaType == "" {
		return
	}

	unreadDelta := 0
	if !evt.Info.IsFromMe {
		unreadDelta = 1
	}
	_ = c.msgStore.UpsertChat(chatJID, chatName, isGroup, ts, unreadDelta)
	_ = c.msgStore.UpsertMessage(sm)

	if c.onIncoming != nil {
		text := sm.Content
		if text == "" {
			text = sm.Caption
		}
		if text == "" && sm.MediaType != "" {
			if sm.Filename != "" {
				text = fmt.Sprintf("[%s: %s]", sm.MediaType, sm.Filename)
			} else {
				text = fmt.Sprintf("[%s]", sm.MediaType)
			}
		}
		isSelfChat := !isGroup && meJID != "" && sameWhatsAppUser(chatJID, meJID)
		mentionedMe := isJIDMentioned(extractMentionedJIDs(evt.Message), meJID)
		if evt.Info.IsFromMe {
			if c.echo.ConsumeIfEcho(evt.Info.ID, chatJID, text) {
				return
			}
			// Never emit casual outgoing messages to other chats; only emit in self-chat
			// ("Message Yourself"), a dedicated 1-person solo group, or when the owner
			// explicitly starts with @wake or /command.
			trimmed := strings.TrimSpace(text)
			if !isSelfChat && !isSoloGroup && !strings.HasPrefix(trimmed, "@") && !strings.HasPrefix(trimmed, "/") {
				return
			}
		}
		resolvedChat := chatName
		if resolvedChat == "" {
			resolvedChat = c.msgStore.ContactDisplayName(chatJID)
		}
		evType := "message.dm"
		if evt.Info.IsFromMe {
			evType = "message.self"
		} else if isGroup {
			if mentionedMe {
				evType = "message.mention"
			} else {
				evType = "message.group"
			}
		}
		c.onIncoming(IncomingEvent{
			EventType:   evType,
			ChatJID:     chatJID,
			ChatName:    resolvedChat,
			SenderJID:   senderJID,
			SenderName:  senderName,
			MessageID:   evt.Info.ID,
			Text:        text,
			MediaType:   sm.MediaType,
			Filename:    sm.Filename,
			TimestampMs: ts * 1000,
			IsGroup:     isGroup,
			IsFromMe:    evt.Info.IsFromMe,
			IsSelfChat:  isSelfChat,
			MentionedMe: mentionedMe,
		})
	}
}

func extractProtoMessage(id, chatJID, senderJID, senderName string, ts int64, fromMe bool, raw *waE2E.Message) StoredMessage {
	// Unwrap ephemeral / view-once / document-with-caption wrappers.
	msg := raw
	for i := 0; i < 4 && msg != nil; i++ {
		switch {
		case msg.GetEphemeralMessage() != nil && msg.GetEphemeralMessage().GetMessage() != nil:
			msg = msg.GetEphemeralMessage().GetMessage()
		case msg.GetViewOnceMessage() != nil && msg.GetViewOnceMessage().GetMessage() != nil:
			msg = msg.GetViewOnceMessage().GetMessage()
		case msg.GetViewOnceMessageV2() != nil && msg.GetViewOnceMessageV2().GetMessage() != nil:
			msg = msg.GetViewOnceMessageV2().GetMessage()
		case msg.GetDocumentWithCaptionMessage() != nil && msg.GetDocumentWithCaptionMessage().GetMessage() != nil:
			msg = msg.GetDocumentWithCaptionMessage().GetMessage()
		default:
			i = 4
		}
	}

	sm := StoredMessage{
		Message: Message{
			ID:         id,
			ChatJID:    chatJID,
			SenderJID:  senderJID,
			SenderName: senderName,
			Timestamp:  ts,
			IsFromMe:   fromMe,
		},
	}
	if msg == nil {
		return sm
	}

	var ci *waE2E.ContextInfo
	switch {
	case msg.GetConversation() != "":
		sm.Content = msg.GetConversation()
	case msg.GetExtendedTextMessage() != nil:
		et := msg.GetExtendedTextMessage()
		sm.Content = et.GetText()
		ci = et.GetContextInfo()
	case msg.GetImageMessage() != nil:
		im := msg.GetImageMessage()
		sm.MediaType = "image"
		sm.MimeType = im.GetMimetype()
		sm.Caption = im.GetCaption()
		sm.FileLength = im.GetFileLength()
		sm.URL = im.GetURL()
		sm.DirectPath = im.GetDirectPath()
		sm.MediaKey = im.GetMediaKey()
		sm.FileSHA256 = im.GetFileSHA256()
		sm.FileEncSHA256 = im.GetFileEncSHA256()
		ci = im.GetContextInfo()
	case msg.GetVideoMessage() != nil:
		vm := msg.GetVideoMessage()
		sm.MediaType = "video"
		sm.MimeType = vm.GetMimetype()
		sm.Caption = vm.GetCaption()
		sm.FileLength = vm.GetFileLength()
		sm.URL = vm.GetURL()
		sm.DirectPath = vm.GetDirectPath()
		sm.MediaKey = vm.GetMediaKey()
		sm.FileSHA256 = vm.GetFileSHA256()
		sm.FileEncSHA256 = vm.GetFileEncSHA256()
		ci = vm.GetContextInfo()
	case msg.GetAudioMessage() != nil:
		am := msg.GetAudioMessage()
		sm.MediaType = "audio"
		sm.MimeType = am.GetMimetype()
		sm.FileLength = am.GetFileLength()
		sm.URL = am.GetURL()
		sm.DirectPath = am.GetDirectPath()
		sm.MediaKey = am.GetMediaKey()
		sm.FileSHA256 = am.GetFileSHA256()
		sm.FileEncSHA256 = am.GetFileEncSHA256()
		ci = am.GetContextInfo()
	case msg.GetDocumentMessage() != nil:
		dm := msg.GetDocumentMessage()
		sm.MediaType = "document"
		sm.MimeType = dm.GetMimetype()
		sm.Filename = dm.GetFileName()
		sm.Caption = dm.GetCaption()
		sm.FileLength = dm.GetFileLength()
		sm.URL = dm.GetURL()
		sm.DirectPath = dm.GetDirectPath()
		sm.MediaKey = dm.GetMediaKey()
		sm.FileSHA256 = dm.GetFileSHA256()
		sm.FileEncSHA256 = dm.GetFileEncSHA256()
		ci = dm.GetContextInfo()
	case msg.GetStickerMessage() != nil:
		st := msg.GetStickerMessage()
		sm.MediaType = "sticker"
		sm.MimeType = st.GetMimetype()
		sm.FileLength = st.GetFileLength()
		sm.URL = st.GetURL()
		sm.DirectPath = st.GetDirectPath()
		sm.MediaKey = st.GetMediaKey()
		sm.FileSHA256 = st.GetFileSHA256()
		sm.FileEncSHA256 = st.GetFileEncSHA256()
		ci = st.GetContextInfo()
	}

	if ci != nil && ci.GetStanzaID() != "" {
		sm.QuotedID = ci.GetStanzaID()
		sm.QuotedSender = ci.GetParticipant()
		if qm := ci.GetQuotedMessage(); qm != nil {
			if qm.GetConversation() != "" {
				sm.QuotedContent = qm.GetConversation()
			} else if qm.GetExtendedTextMessage() != nil {
				sm.QuotedContent = qm.GetExtendedTextMessage().GetText()
			}
		}
	}
	return sm
}

func (c *WAClient) DownloadMedia(ctx context.Context, chatJID, messageID string) (map[string]any, error) {
	if err := c.ConnectIfPaired(ctx); err != nil {
		return nil, err
	}
	sm, err := c.msgStore.GetMessage(chatJID, messageID)
	if err != nil {
		return nil, fmt.Errorf("message not found: %w", err)
	}
	if sm.MediaType == "" {
		return nil, errors.New("this message has no media attachment")
	}
	if sm.LocalPath != "" {
		if fi, err := os.Stat(sm.LocalPath); err == nil && !fi.IsDir() {
			return map[string]any{
				"local_path": sm.LocalPath,
				"media_type": sm.MediaType,
				"mime_type":  sm.MimeType,
				"filename":   filepath.Base(sm.LocalPath),
				"size_bytes": fi.Size(),
				"cached":     true,
			}, nil
		}
	}
	if sm.DirectPath == "" || len(sm.MediaKey) == 0 {
		return nil, errors.New("media metadata is incomplete and cannot be downloaded")
	}

	waMediaType, mmsType := mapDownloadMediaType(sm.MediaType)
	data, err := c.wa.DownloadMediaWithPath(
		ctx,
		sm.DirectPath,
		sm.FileEncSHA256,
		sm.FileSHA256,
		sm.MediaKey,
		waMediaType,
		mmsType,
		len(sm.FileSHA256) == 0,
	)
	if err != nil {
		return nil, fmt.Errorf("download media: %w", err)
	}

	dir := mediaDirPath(c.dataDir)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	fname := safeDownloadFilename(messageID, sm.Filename, sm.MimeType, sm.MediaType)
	outPath := filepath.Join(dir, fname)
	if err := os.WriteFile(outPath, data, 0o600); err != nil {
		return nil, err
	}
	_ = c.msgStore.UpdateLocalMediaPath(chatJID, messageID, outPath)

	return map[string]any{
		"local_path": outPath,
		"media_type": sm.MediaType,
		"mime_type":  sm.MimeType,
		"filename":   fname,
		"size_bytes": len(data),
		"cached":     false,
	}, nil
}

func mapDownloadMediaType(kind string) (whatsmeow.MediaType, string) {
	switch kind {
	case "image", "sticker":
		return whatsmeow.MediaImage, "image"
	case "video":
		return whatsmeow.MediaVideo, "video"
	case "audio":
		return whatsmeow.MediaAudio, "audio"
	default:
		return whatsmeow.MediaDocument, "document"
	}
}

func safeDownloadFilename(msgID, origName, mimeType, mediaType string) string {
	base := filepath.Base(strings.TrimSpace(origName))
	if base == "" || base == "." || base == "/" {
		ext := extForMime(mimeType, mediaType)
		base = fmt.Sprintf("%s_%s%s", mediaType, sanitizeName(msgID), ext)
	} else {
		base = fmt.Sprintf("%s_%s", sanitizeName(msgID), sanitizeName(base))
	}
	return base
}

func sanitizeName(s string) string {
	var b strings.Builder
	for _, r := range s {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '-' || r == '_':
			b.WriteRune(r)
		default:
			b.WriteByte('_')
		}
	}
	out := strings.Trim(b.String(), "._")
	if out == "" {
		return "file"
	}
	if len(out) > 120 {
		return out[len(out)-120:]
	}
	return out
}

func extForMime(mimeType, mediaType string) string {
	mt := strings.ToLower(strings.Split(mimeType, ";")[0])
	switch mt {
	case "image/jpeg":
		return ".jpg"
	case "image/png":
		return ".png"
	case "image/webp":
		return ".webp"
	case "image/gif":
		return ".gif"
	case "video/mp4":
		return ".mp4"
	case "video/quicktime":
		return ".mov"
	case "audio/ogg":
		return ".ogg"
	case "audio/mpeg":
		return ".mp3"
	case "audio/mp4":
		return ".m4a"
	case "application/pdf":
		return ".pdf"
	case "application/zip":
		return ".zip"
	}
	if exts, err := mime.ExtensionsByType(mt); err == nil && len(exts) > 0 {
		return exts[0]
	}
	switch mediaType {
	case "image":
		return ".jpg"
	case "video":
		return ".mp4"
	case "audio":
		return ".ogg"
	default:
		return ".bin"
	}
}

func (c *WAClient) resolveTargetJID(recipient string) (types.JID, error) {
	jidStr, _, err := c.msgStore.ResolveChatOrContact(recipient)
	if err != nil {
		return types.EmptyJID, err
	}
	j, err := types.ParseJID(jidStr)
	if err != nil {
		return types.EmptyJID, fmt.Errorf("invalid JID %q: %w", jidStr, err)
	}
	return j, nil
}

func (c *WAClient) replyContextInfo(chatJID, replyToID string) *waE2E.ContextInfo {
	if strings.TrimSpace(replyToID) == "" {
		return nil
	}
	ci := &waE2E.ContextInfo{
		StanzaID: proto.String(replyToID),
	}
	if sm, err := c.msgStore.GetMessage(chatJID, replyToID); err == nil {
		if sm.SenderJID != "" {
			ci.Participant = proto.String(sm.SenderJID)
		}
		if sm.Content != "" {
			ci.QuotedMessage = &waE2E.Message{Conversation: proto.String(sm.Content)}
		}
	}
	return ci
}

func (c *WAClient) SendMessage(ctx context.Context, recipient, text, replyToID string) (map[string]any, error) {
	if strings.TrimSpace(text) == "" {
		return nil, errors.New("text is required")
	}
	if err := c.ConnectIfPaired(ctx); err != nil {
		return nil, err
	}
	to, err := c.resolveTargetJID(recipient)
	if err != nil {
		return nil, err
	}
	if err := c.limiter.Allow(to.String()); err != nil {
		return nil, err
	}

	var msg *waE2E.Message
	if ci := c.replyContextInfo(to.String(), replyToID); ci != nil {
		msg = &waE2E.Message{
			ExtendedTextMessage: &waE2E.ExtendedTextMessage{
				Text:        proto.String(text),
				ContextInfo: ci,
			},
		}
	} else {
		msg = &waE2E.Message{Conversation: proto.String(text)}
	}

	c.echo.RememberPending(to.String(), text)
	resp, err := c.wa.SendMessage(ctx, to, msg)
	if err != nil {
		return nil, fmt.Errorf("send message: %w", err)
	}
	c.echo.RememberID(resp.ID)
	ts := resp.Timestamp.Unix()
	if ts <= 0 {
		ts = time.Now().Unix()
	}
	meJID := ""
	if c.IsPaired() {
		meJID = c.wa.Store.ID.ToNonAD().String()
	}
	_ = c.msgStore.UpsertChat(to.String(), "", to.Server == types.GroupServer, ts, 0)
	_ = c.msgStore.UpsertMessage(StoredMessage{
		Message: Message{
			ID:         resp.ID,
			ChatJID:    to.String(),
			SenderJID:  meJID,
			SenderName: "Me",
			Content:    text,
			Timestamp:  ts,
			IsFromMe:   true,
			QuotedID:   replyToID,
		},
	})
	return map[string]any{
		"message_id": resp.ID,
		"chat_jid":   to.String(),
		"timestamp":  ts,
		"sent":       true,
	}, nil
}

func classifyUpload(filePath string, data []byte, asDocument bool) (kind string, waType whatsmeow.MediaType, mimeType string) {
	ext := strings.ToLower(filepath.Ext(filePath))
	mimeType = mime.TypeByExtension(ext)
	if mimeType == "" {
		mimeType = http.DetectContentType(data)
	}
	mimeType = strings.Split(mimeType, ";")[0]

	if asDocument {
		return "document", whatsmeow.MediaDocument, mimeType
	}
	switch {
	case strings.HasPrefix(mimeType, "image/") && mimeType != "image/svg+xml":
		return "image", whatsmeow.MediaImage, mimeType
	case strings.HasPrefix(mimeType, "video/"):
		return "video", whatsmeow.MediaVideo, mimeType
	case strings.HasPrefix(mimeType, "audio/"):
		return "audio", whatsmeow.MediaAudio, mimeType
	default:
		return "document", whatsmeow.MediaDocument, mimeType
	}
}

func (c *WAClient) SendFile(ctx context.Context, recipient, filePath, caption, filename, replyToID string, asDocument bool) (map[string]any, error) {
	if strings.TrimSpace(filePath) == "" {
		return nil, errors.New("file_path is required")
	}
	if err := c.ConnectIfPaired(ctx); err != nil {
		return nil, err
	}
	fi, err := os.Stat(filePath)
	if err != nil {
		return nil, fmt.Errorf("read file: %w", err)
	}
	if fi.IsDir() {
		return nil, errors.New("file_path must be a file, not a directory")
	}
	if fi.Size() > MaxUploadBytes {
		return nil, fmt.Errorf("file is too large (%d bytes; max %d bytes)", fi.Size(), MaxUploadBytes)
	}
	data, err := os.ReadFile(filePath)
	if err != nil {
		return nil, fmt.Errorf("read file: %w", err)
	}

	to, err := c.resolveTargetJID(recipient)
	if err != nil {
		return nil, err
	}
	if err := c.limiter.Allow(to.String()); err != nil {
		return nil, err
	}

	if strings.TrimSpace(filename) == "" {
		filename = filepath.Base(filePath)
	}
	kind, waMediaType, mimeType := classifyUpload(filename, data, asDocument)
	up, err := c.wa.Upload(ctx, data, waMediaType)
	if err != nil {
		return nil, fmt.Errorf("upload media: %w", err)
	}

	ci := c.replyContextInfo(to.String(), replyToID)
	var msg *waE2E.Message
	switch kind {
	case "image":
		msg = &waE2E.Message{
			ImageMessage: &waE2E.ImageMessage{
				Caption:       proto.String(caption),
				Mimetype:      proto.String(mimeType),
				URL:           &up.URL,
				DirectPath:    &up.DirectPath,
				MediaKey:      up.MediaKey,
				FileEncSHA256: up.FileEncSHA256,
				FileSHA256:    up.FileSHA256,
				FileLength:    &up.FileLength,
				ContextInfo:   ci,
			},
		}
	case "video":
		msg = &waE2E.Message{
			VideoMessage: &waE2E.VideoMessage{
				Caption:       proto.String(caption),
				Mimetype:      proto.String(mimeType),
				URL:           &up.URL,
				DirectPath:    &up.DirectPath,
				MediaKey:      up.MediaKey,
				FileEncSHA256: up.FileEncSHA256,
				FileSHA256:    up.FileSHA256,
				FileLength:    &up.FileLength,
				ContextInfo:   ci,
			},
		}
	case "audio":
		msg = &waE2E.Message{
			AudioMessage: &waE2E.AudioMessage{
				Mimetype:      proto.String(mimeType),
				URL:           &up.URL,
				DirectPath:    &up.DirectPath,
				MediaKey:      up.MediaKey,
				FileEncSHA256: up.FileEncSHA256,
				FileSHA256:    up.FileSHA256,
				FileLength:    &up.FileLength,
				ContextInfo:   ci,
			},
		}
	default:
		msg = &waE2E.Message{
			DocumentMessage: &waE2E.DocumentMessage{
				Title:         proto.String(filename),
				FileName:      proto.String(filename),
				Caption:       proto.String(caption),
				Mimetype:      proto.String(mimeType),
				URL:           &up.URL,
				DirectPath:    &up.DirectPath,
				MediaKey:      up.MediaKey,
				FileEncSHA256: up.FileEncSHA256,
				FileSHA256:    up.FileSHA256,
				FileLength:    &up.FileLength,
				ContextInfo:   ci,
			},
		}
	}

	c.echo.RememberPending(to.String(), caption)
	resp, err := c.wa.SendMessage(ctx, to, msg)
	if err != nil {
		return nil, fmt.Errorf("send file: %w", err)
	}
	c.echo.RememberID(resp.ID)
	ts := resp.Timestamp.Unix()
	if ts <= 0 {
		ts = time.Now().Unix()
	}
	meJID := ""
	if c.IsPaired() {
		meJID = c.wa.Store.ID.ToNonAD().String()
	}
	_ = c.msgStore.UpsertChat(to.String(), "", to.Server == types.GroupServer, ts, 0)
	_ = c.msgStore.UpsertMessage(StoredMessage{
		Message: Message{
			ID:         resp.ID,
			ChatJID:    to.String(),
			SenderJID:  meJID,
			SenderName: "Me",
			Caption:    caption,
			Timestamp:  ts,
			IsFromMe:   true,
			MediaType:  kind,
			MimeType:   mimeType,
			Filename:   filename,
			FileLength: up.FileLength,
			LocalPath:  filePath,
		},
		URL:           up.URL,
		DirectPath:    up.DirectPath,
		MediaKey:      up.MediaKey,
		FileSHA256:    up.FileSHA256,
		FileEncSHA256: up.FileEncSHA256,
	})
	return map[string]any{
		"message_id": resp.ID,
		"chat_jid":   to.String(),
		"media_type": kind,
		"mime_type":  mimeType,
		"filename":   filename,
		"size_bytes": len(data),
		"timestamp":  ts,
		"sent":       true,
	}, nil
}

func (c *WAClient) SendReaction(ctx context.Context, chatJID, messageID, emoji string) (map[string]any, error) {
	if strings.TrimSpace(messageID) == "" {
		return nil, errors.New("message_id is required")
	}
	if err := c.ConnectIfPaired(ctx); err != nil {
		return nil, err
	}
	chat, err := c.resolveTargetJID(chatJID)
	if err != nil {
		return nil, err
	}
	if err := c.limiter.Allow(chat.String()); err != nil {
		return nil, err
	}
	sender := types.EmptyJID
	fromMe := false
	if sm, err := c.msgStore.GetMessage(chat.String(), messageID); err == nil {
		fromMe = sm.IsFromMe
		if sm.SenderJID != "" {
			if j, jerr := types.ParseJID(sm.SenderJID); jerr == nil {
				sender = j
			}
		}
	}
	msg := &waE2E.Message{
		ReactionMessage: &waE2E.ReactionMessage{
			Key: &waCommon.MessageKey{
				RemoteJID: proto.String(chat.String()),
				FromMe:    proto.Bool(fromMe),
				ID:        proto.String(messageID),
			},
			Text:              proto.String(emoji),
			SenderTimestampMS: proto.Int64(time.Now().UnixMilli()),
		},
	}
	if chat.Server == types.GroupServer && !fromMe && sender.User != "" {
		msg.ReactionMessage.Key.Participant = proto.String(sender.String())
	}
	resp, err := c.wa.SendMessage(ctx, chat, msg)
	if err != nil {
		return nil, fmt.Errorf("send reaction: %w", err)
	}
	return map[string]any{
		"message_id": resp.ID,
		"chat_jid":   chat.String(),
		"emoji":      emoji,
		"sent":       true,
	}, nil
}

// RunPair links a companion device and writes newline-delimited JSON events to emit.
func RunPair(ctx context.Context, dataDir string, emit func(map[string]any)) error {
	initDeviceProps()
	container, err := openSQLStore(ctx, dataDir)
	if err != nil {
		return err
	}
	defer container.Close()

	dev, err := container.GetFirstDevice(ctx)
	if err != nil {
		return err
	}
	if dev.ID != nil {
		jid := dev.ID.ToNonAD().String()
		if st, serr := OpenMessageStore(messagesDBPath(dataDir)); serr == nil {
			if wiped, _ := st.EnsureOwner(jid); wiped {
				_ = os.RemoveAll(mediaDirPath(dataDir))
			}
			_ = st.Close()
		}
		m := PairedMeta{JID: jid, Phone: jidPhone(jid), Name: dev.PushName, PairedAt: time.Now().Unix()}
		_ = writePairedMeta(dataDir, m)
		emit(map[string]any{"state": "paired", "jid": m.JID, "phone": m.Phone, "name": m.Name})
		return nil
	}

	wa := whatsmeow.NewClient(dev, waLog.Noop)
	defer wa.Disconnect()

	qrChan, err := wa.GetQRChannel(ctx)
	if err != nil {
		return err
	}
	if err := wa.Connect(); err != nil {
		return err
	}

	for evt := range qrChan {
		switch evt.Event {
		case "code":
			emit(map[string]any{"state": "qr", "code": evt.Code})
		case "success":
			jid := ""
			name := ""
			if wa.Store != nil && wa.Store.ID != nil {
				jid = wa.Store.ID.ToNonAD().String()
				name = wa.Store.PushName
			}
			if jid != "" {
				if st, serr := OpenMessageStore(messagesDBPath(dataDir)); serr == nil {
					if wiped, _ := st.EnsureOwner(jid); wiped {
						_ = os.RemoveAll(mediaDirPath(dataDir))
					}
					_ = st.Close()
				}
			}
			m := PairedMeta{JID: jid, Phone: jidPhone(jid), Name: name, PairedAt: time.Now().Unix()}
			_ = writePairedMeta(dataDir, m)
			emit(map[string]any{"state": "paired", "jid": m.JID, "phone": m.Phone, "name": m.Name})
			// Brief pause so initial device handshake settles cleanly before closing.
			time.Sleep(1500 * time.Millisecond)
			return nil
		case "timeout":
			emit(map[string]any{"state": "timeout", "message": "QR code expired before it was scanned."})
			return errors.New("pairing timed out")
		default:
			if evt.Error != nil {
				emit(map[string]any{"state": "error", "message": evt.Error.Error()})
				return evt.Error
			}
		}
	}
	return nil
}

// RunLogout unlinks the companion device on WhatsApp and removes all local data for this server.
func RunLogout(ctx context.Context, dataDir string) error {
	initDeviceProps()
	if _, err := os.Stat(sessionDBPath(dataDir)); err == nil {
		if container, err := openSQLStore(ctx, dataDir); err == nil {
			if dev, err := container.GetFirstDevice(ctx); err == nil && dev.ID != nil {
				wa := whatsmeow.NewClient(dev, waLog.Noop)
				if err := wa.Connect(); err == nil {
					lctx, cancel := context.WithTimeout(ctx, 5*time.Second)
					_ = wa.Logout(lctx)
					cancel()
					wa.Disconnect()
				}
			}
			_ = container.Close()
		}
	}
	for _, name := range []string{"session.db", "session.db-wal", "session.db-shm", "messages.db", "messages.db-wal", "messages.db-shm", "paired.json"} {
		_ = os.Remove(filepath.Join(dataDir, name))
	}
	_ = os.RemoveAll(mediaDirPath(dataDir))
	return nil
}
