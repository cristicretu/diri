package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gotd/td/session"
	"github.com/gotd/td/telegram"
	"github.com/gotd/td/telegram/auth"
	"github.com/gotd/td/telegram/auth/qrlogin"
	"github.com/gotd/td/telegram/downloader"
	"github.com/gotd/td/telegram/uploader"
	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"
)

// Optional build-time defaults via `-ldflags "-X main.defaultAPIID=... -X main.defaultAPIHash=..."`.
var (
	defaultAPIID   string
	defaultAPIHash string
)

type PairedMeta struct {
	UserID   int64  `json:"user_id"`
	Username string `json:"username,omitempty"`
	Phone    string `json:"phone,omitempty"`
	Name     string `json:"name,omitempty"`
	PairedAt int64  `json:"paired_at"`
}

type IncomingEvent struct {
	EventType   string `json:"event_type"` // message.dm | message.group | message.channel | message.mention | message.self
	ChatID      string `json:"chat_id"`
	ChatName    string `json:"chat_name"`
	SenderID    string `json:"sender_id"`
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

func pairedMetaPath(dataDir string) string { return filepath.Join(dataDir, "paired.json") }
func sessionPath(dataDir string) string    { return filepath.Join(dataDir, "session.json") }
func messagesDBPath(dataDir string) string { return filepath.Join(dataDir, "messages.db") }
func mediaDirPath(dataDir string) string   { return filepath.Join(dataDir, "media") }

func ReadPairedMeta(dataDir string) (PairedMeta, bool) {
	b, err := os.ReadFile(pairedMetaPath(dataDir))
	if err != nil {
		return PairedMeta{}, false
	}
	var m PairedMeta
	if err := json.Unmarshal(b, &m); err != nil || m.UserID == 0 {
		return PairedMeta{}, false
	}
	return m, true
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

func resolveCredentials() (int, string, error) {
	idStr := strings.TrimSpace(os.Getenv("DIRI_TELEGRAM_API_ID"))
	if idStr == "" {
		idStr = strings.TrimSpace(defaultAPIID)
	}
	hash := strings.TrimSpace(os.Getenv("DIRI_TELEGRAM_API_HASH"))
	if hash == "" {
		hash = strings.TrimSpace(defaultAPIHash)
	}
	if idStr == "" || hash == "" {
		return 0, "", fmt.Errorf("Telegram API credentials are not configured. Add your API ID and API hash in Settings > MCP servers.")
	}
	id, err := strconv.Atoi(idStr)
	if err != nil || id <= 0 {
		return 0, "", fmt.Errorf("Telegram API ID must be a positive integer")
	}
	return id, hash, nil
}

// secureFileStorage wraps session.FileStorage and enforces 0600 permissions on every write.
type secureFileStorage struct {
	inner session.FileStorage
}

func (s *secureFileStorage) LoadSession(ctx context.Context) ([]byte, error) {
	return s.inner.LoadSession(ctx)
}

func (s *secureFileStorage) StoreSession(ctx context.Context, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(s.inner.Path), 0o700); err != nil {
		return err
	}
	if err := s.inner.StoreSession(ctx, data); err != nil {
		return err
	}
	_ = os.Chmod(s.inner.Path, 0o600)
	return nil
}

func wipeLocalFiles(dataDir string) {
	for _, p := range []string{
		pairedMetaPath(dataDir),
		sessionPath(dataDir),
		messagesDBPath(dataDir),
		messagesDBPath(dataDir) + "-wal",
		messagesDBPath(dataDir) + "-shm",
	} {
		_ = os.Remove(p)
	}
	_ = os.RemoveAll(mediaDirPath(dataDir))
}

func userDisplayName(u *tg.User) string {
	if u == nil {
		return ""
	}
	name := strings.TrimSpace(strings.TrimSpace(u.FirstName) + " " + strings.TrimSpace(u.LastName))
	if name != "" {
		return name
	}
	if u.Username != "" {
		return "@" + u.Username
	}
	return strconv.FormatInt(u.ID, 10)
}

// RunPair performs Telegram MTProto QR login, handling DC migration and optional 2FA Cloud Password.
func RunPair(ctx context.Context, dataDir string, in io.Reader, emit func(map[string]any)) error {
	apiID, apiHash, err := resolveCredentials()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return err
	}

	// Remove stale session before starting fresh QR login if not paired.
	if _, paired := ReadPairedMeta(dataDir); !paired {
		_ = os.Remove(sessionPath(dataDir))
	}

	dispatcher := tg.NewUpdateDispatcher()
	loggedIn := qrlogin.OnLoginToken(dispatcher)
	storage := &secureFileStorage{inner: session.FileStorage{Path: sessionPath(dataDir)}}

	client := telegram.NewClient(apiID, apiHash, telegram.Options{
		SessionStorage: storage,
		UpdateHandler:  dispatcher,
		Device: telegram.DeviceConfig{
			DeviceModel:   "Diri",
			SystemVersion: "macOS",
			AppVersion:    ServerVersion,
		},
	})

	stdinScanner := bufio.NewScanner(in)
	return client.Run(ctx, func(ctx context.Context) error {
		status, err := client.Auth().Status(ctx)
		if err != nil {
			return fmt.Errorf("check auth status: %w", err)
		}
		if !status.Authorized {
			qr := qrlogin.NewQR(client.API(), apiID, apiHash, qrlogin.Options{
				Migrate: client.MigrateTo,
			})
			_, err = qr.Auth(ctx, loggedIn, func(ctx context.Context, token qrlogin.Token) error {
				emit(map[string]any{"state": "qr", "code": token.URL()})
				return nil
			})
			if err != nil {
				if !tgerr.Is(err, "SESSION_PASSWORD_NEEDED") {
					return err
				}
				if err := complete2FA(ctx, client, stdinScanner, emit); err != nil {
					return err
				}
			}
		}

		self, err := client.Self(ctx)
		if err != nil {
			return fmt.Errorf("fetch signed-in user: %w", err)
		}
		ownerID := strconv.FormatInt(self.ID, 10)
		if st, serr := OpenMessageStore(messagesDBPath(dataDir)); serr == nil {
			wiped, _ := st.EnsureOwner(ownerID)
			_ = st.Close()
			if wiped {
				_ = os.RemoveAll(mediaDirPath(dataDir))
			}
		}
		meta := PairedMeta{
			UserID:   self.ID,
			Username: self.Username,
			Phone:    self.Phone,
			Name:     userDisplayName(self),
			PairedAt: time.Now().Unix(),
		}
		if err := writePairedMeta(dataDir, meta); err != nil {
			return err
		}
		emit(map[string]any{
			"state":    "paired",
			"user_id":  meta.UserID,
			"username": meta.Username,
			"phone":    meta.Phone,
			"name":     meta.Name,
		})
		return nil
	})
}

func isInvalidPasswordErr(err error) bool {
	if err == nil {
		return false
	}
	return errors.Is(err, auth.ErrPasswordInvalid) || tgerr.Is(err, "PASSWORD_HASH_INVALID")
}

func complete2FA(ctx context.Context, client *telegram.Client, sc *bufio.Scanner, emit func(map[string]any)) error {
	hint := ""
	if pwdInfo, err := client.API().AccountGetPassword(ctx); err == nil {
		hint = pwdInfo.Hint
	}
	return complete2FAWith(ctx, hint, sc, emit, func(ctx context.Context, pwd string) error {
		_, err := client.Auth().Password(ctx, pwd)
		return err
	})
}

func complete2FAWith(ctx context.Context, hint string, sc *bufio.Scanner, emit func(map[string]any), verify func(context.Context, string) error) error {
	const maxAttempts = 10
	errMsg := ""
	attempts := 0
	for {
		payload := map[string]any{"state": "password_needed", "hint": hint}
		if errMsg != "" {
			payload["error"] = errMsg
		}
		emit(payload)

		lineCh := make(chan string, 1)
		eofCh := make(chan struct{}, 1)
		go func() {
			if sc.Scan() {
				lineCh <- strings.TrimRight(sc.Text(), "\r\n")
			} else {
				close(eofCh)
			}
		}()

		var pwd string
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-eofCh:
			return fmt.Errorf("two-step verification cancelled")
		case pwd = <-lineCh:
		}

		if pwd == "" {
			errMsg = "Password cannot be empty."
			continue
		}
		attempts++
		if err := verify(ctx, pwd); err != nil {
			if isInvalidPasswordErr(err) {
				if attempts >= maxAttempts {
					return fmt.Errorf("too many incorrect password attempts")
				}
				errMsg = "Incorrect password. Try again."
				continue
			}
			return err
		}
		return nil
	}
}

// RunLogout calls auth.logOut when possible and wipes all local session, DB, and media files.
func RunLogout(ctx context.Context, dataDir string) error {
	if _, err := os.Stat(sessionPath(dataDir)); err == nil {
		if apiID, apiHash, cerr := resolveCredentials(); cerr == nil {
			tctx, cancel := context.WithTimeout(ctx, 6*time.Second)
			defer cancel()
			storage := &secureFileStorage{inner: session.FileStorage{Path: sessionPath(dataDir)}}
			client := telegram.NewClient(apiID, apiHash, telegram.Options{
				SessionStorage: storage,
				NoUpdates:      true,
			})
			_ = client.Run(tctx, func(ctx context.Context) error {
				_, _ = client.API().AuthLogOut(ctx)
				return nil
			})
		}
	}
	wipeLocalFiles(dataDir)
	return nil
}

// TGClient manages the local SQLite FTS5 cache and live MTProto session for MCP serving.
type TGClient struct {
	dataDir  string
	msgStore *MessageStore
	limiter  *SendLimiter
	echo     *EchoTracker
	onEvent  func(IncomingEvent)

	mu        sync.RWMutex
	api       *tg.Client
	client    *telegram.Client
	selfID    int64
	paired    bool
	connected bool
	cancel    context.CancelFunc
	doneCh    chan struct{}
}

func NewTGClient(ctx context.Context, dataDir string, onEvent func(IncomingEvent)) (*TGClient, error) {
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, err
	}
	st, err := OpenMessageStore(messagesDBPath(dataDir))
	if err != nil {
		return nil, err
	}
	meta, isPaired := ReadPairedMeta(dataDir)
	if isPaired {
		wiped, _ := st.EnsureOwner(strconv.FormatInt(meta.UserID, 10))
		if wiped {
			_ = os.RemoveAll(mediaDirPath(dataDir))
		}
	}
	return &TGClient{
		dataDir:  dataDir,
		msgStore: st,
		limiter:  NewSendLimiter(),
		echo:     NewEchoTracker(),
		onEvent:  onEvent,
		selfID:   meta.UserID,
		paired:   isPaired,
	}, nil
}

func (c *TGClient) Close() {
	c.mu.Lock()
	cancel := c.cancel
	done := c.doneCh
	c.cancel = nil
	c.mu.Unlock()
	if cancel != nil {
		cancel()
		if done != nil {
			select {
			case <-done:
			case <-time.After(3 * time.Second):
			}
		}
	}
	if c.msgStore != nil {
		_ = c.msgStore.Close()
	}
}

func (c *TGClient) IsPaired() bool {
	c.mu.RLock()
	p := c.paired
	c.mu.RUnlock()
	if !p {
		return false
	}
	_, ok := ReadPairedMeta(c.dataDir)
	return ok
}

// HandleAuthLost wipes all cached messages, media, session, and paired metadata immediately
// when the Telegram session is revoked remotely (AUTH_KEY_UNREGISTERED / SESSION_REVOKED).
func (c *TGClient) HandleAuthLost() {
	c.mu.Lock()
	c.paired = false
	c.connected = false
	c.api = nil
	cancel := c.cancel
	c.cancel = nil
	c.mu.Unlock()

	if c.msgStore != nil {
		_ = c.msgStore.WipeAll()
	}
	_ = os.RemoveAll(mediaDirPath(c.dataDir))
	_ = os.Remove(sessionPath(c.dataDir))
	_ = os.Remove(pairedMetaPath(c.dataDir))
	if cancel != nil {
		cancel()
	}
}

func isAuthRevokedError(err error) bool {
	if err == nil {
		return false
	}
	return telegram.IsAuthLost(err) || tgerr.Is(err, "AUTH_KEY_UNREGISTERED", "SESSION_REVOKED", "SESSION_EXPIRED", "USER_DEACTIVATED")
}

func (c *TGClient) ConnectIfPaired(ctx context.Context) error {
	if !c.IsPaired() {
		return nil
	}
	apiID, apiHash, err := resolveCredentials()
	if err != nil {
		return err
	}

	runCtx, cancel := context.WithCancel(ctx)
	doneCh := make(chan struct{})
	c.mu.Lock()
	c.cancel = cancel
	c.doneCh = doneCh
	c.mu.Unlock()
	defer close(doneCh)

	dispatcher := tg.NewUpdateDispatcher()
	dispatcher.OnNewMessage(func(ctx context.Context, e tg.Entities, u *tg.UpdateNewMessage) error {
		c.handleIncomingMessage(e, u.Message)
		return nil
	})
	dispatcher.OnNewChannelMessage(func(ctx context.Context, e tg.Entities, u *tg.UpdateNewChannelMessage) error {
		c.handleIncomingMessage(e, u.Message)
		return nil
	})

	storage := &secureFileStorage{inner: session.FileStorage{Path: sessionPath(c.dataDir)}}
	client := telegram.NewClient(apiID, apiHash, telegram.Options{
		SessionStorage: storage,
		UpdateHandler:  dispatcher,
		Device: telegram.DeviceConfig{
			DeviceModel:   "Diri",
			SystemVersion: "macOS",
			AppVersion:    ServerVersion,
		},
		OnAuthLost: func(ctx context.Context, err error) error {
			c.HandleAuthLost()
			return err
		},
	})

	err = client.Run(runCtx, func(ctx context.Context) error {
		self, err := client.Self(ctx)
		if err != nil {
			if isAuthRevokedError(err) {
				c.HandleAuthLost()
			}
			return err
		}
		ownerID := strconv.FormatInt(self.ID, 10)
		if wiped, _ := c.msgStore.EnsureOwner(ownerID); wiped {
			_ = os.RemoveAll(mediaDirPath(c.dataDir))
		}
		c.mu.Lock()
		c.client = client
		c.api = client.API()
		c.selfID = self.ID
		c.paired = true
		c.connected = true
		c.mu.Unlock()

		_ = writePairedMeta(c.dataDir, PairedMeta{
			UserID:   self.ID,
			Username: self.Username,
			Phone:    self.Phone,
			Name:     userDisplayName(self),
			PairedAt: time.Now().Unix(),
		})

		go c.initialSync(ctx, client.API())
		<-ctx.Done()
		return ctx.Err()
	})
	if err != nil && isAuthRevokedError(err) {
		c.HandleAuthLost()
	}
	c.mu.Lock()
	c.connected = false
	c.api = nil
	c.mu.Unlock()
	return err
}

func (c *TGClient) getAPI() (*tg.Client, error) {
	c.mu.RLock()
	api := c.api
	paired := c.paired
	c.mu.RUnlock()
	if !paired {
		return nil, fmt.Errorf("Telegram is not signed in. Open Diri → Settings → MCP servers and scan the QR code.")
	}
	if api == nil {
		return nil, fmt.Errorf("Telegram is still connecting; retry in a moment")
	}
	return api, nil
}

func (c *TGClient) initialSync(ctx context.Context, api *tg.Client) {
	// Sync contacts first so sender names resolve cleanly.
	if res, err := api.ContactsGetContacts(ctx, 0); err == nil {
		if list, ok := res.(*tg.ContactsContacts); ok {
			for _, uc := range list.Users {
				if u, ok := uc.(*tg.User); ok {
					c.cacheUser(u)
				}
			}
		}
	}

	// Sync recent dialogs + latest messages.
	res, err := api.MessagesGetDialogs(ctx, &tg.MessagesGetDialogsRequest{
		OffsetPeer: &tg.InputPeerEmpty{},
		Limit:      100,
	})
	if err != nil {
		if isAuthRevokedError(err) {
			c.HandleAuthLost()
		}
		return
	}

	var dialogs []tg.DialogClass
	var msgs []tg.MessageClass
	var users []tg.UserClass
	var chats []tg.ChatClass
	switch d := res.(type) {
	case *tg.MessagesDialogs:
		dialogs, msgs, users, chats = d.Dialogs, d.Messages, d.Users, d.Chats
	case *tg.MessagesDialogsSlice:
		dialogs, msgs, users, chats = d.Dialogs, d.Messages, d.Users, d.Chats
	}

	userMap := map[int64]*tg.User{}
	for _, uc := range users {
		if u, ok := uc.(*tg.User); ok {
			userMap[u.ID] = u
			c.cacheUser(u)
		}
	}
	chatMap := map[int64]*tg.Chat{}
	chanMap := map[int64]*tg.Channel{}
	for _, cc := range chats {
		switch ch := cc.(type) {
		case *tg.Chat:
			chatMap[ch.ID] = ch
			_ = c.msgStore.UpsertChat(Chat{
				ChatID:   canonicalChatID("chat", ch.ID),
				PeerType: "chat",
				PeerID:   ch.ID,
				Name:     ch.Title,
				IsGroup:  true,
			})
		case *tg.Channel:
			chanMap[ch.ID] = ch
			_ = c.msgStore.UpsertChat(Chat{
				ChatID:           canonicalChatID("channel", ch.ID),
				PeerType:         "channel",
				PeerID:           ch.ID,
				AccessHash:       ch.AccessHash,
				Name:             ch.Title,
				Username:         ch.Username,
				IsGroup:          ch.Megagroup,
				IsChannel:        ch.Broadcast,
				PreserveUsername: ch.Min && ch.Username == "",
			})
		}
	}

	for _, dc := range dialogs {
		d, ok := dc.(*tg.Dialog)
		if !ok {
			continue
		}
		chatID, peerType, peerID, accessHash, name, uname, phone, isGroup, isChannel, hasEntity := peerMetaFromMaps(d.Peer, userMap, chatMap, chanMap)
		if chatID == "" {
			continue
		}
		_ = c.msgStore.UpsertChat(Chat{
			ChatID:           chatID,
			PeerType:         peerType,
			PeerID:           peerID,
			AccessHash:       accessHash,
			Name:             name,
			Username:         uname,
			Phone:            phone,
			IsGroup:          isGroup,
			IsChannel:        isChannel,
			UnreadCount:      d.UnreadCount,
			PreserveUsername: !hasEntity,
		})
	}

	entities := tg.Entities{
		Users:    userMap,
		Chats:    chatMap,
		Channels: chanMap,
	}
	for _, mc := range msgs {
		c.storeTGMessage(entities, mc, false)
	}
}

func (c *TGClient) cacheUser(u *tg.User) {
	if u == nil {
		return
	}
	uid := strconv.FormatInt(u.ID, 10)
	name := userDisplayName(u)
	preserveUsername := u.Min && u.Username == ""
	_ = c.msgStore.UpsertContact(Contact{
		UserID:           uid,
		AccessHash:       u.AccessHash,
		Phone:            u.Phone,
		Username:         u.Username,
		FirstName:        u.FirstName,
		LastName:         u.LastName,
		DisplayName:      name,
		PreserveUsername: preserveUsername,
	})
	_ = c.msgStore.UpsertChat(Chat{
		ChatID:           uid,
		PeerType:         "user",
		PeerID:           u.ID,
		AccessHash:       u.AccessHash,
		Name:             name,
		Username:         u.Username,
		Phone:            u.Phone,
		UnreadCount:      -1,
		PreserveUsername: preserveUsername,
	})
}

func canonicalChatID(peerType string, id int64) string {
	switch peerType {
	case "chat":
		return strconv.FormatInt(-id, 10)
	case "channel":
		return fmt.Sprintf("-100%d", id)
	default:
		return strconv.FormatInt(id, 10)
	}
}

func peerMetaFromMaps(
	p tg.PeerClass,
	users map[int64]*tg.User,
	chats map[int64]*tg.Chat,
	chans map[int64]*tg.Channel,
) (chatID, peerType string, peerID, accessHash int64, name, username, phone string, isGroup, isChannel, hasEntity bool) {
	switch v := p.(type) {
	case *tg.PeerUser:
		peerType = "user"
		peerID = v.UserID
		chatID = canonicalChatID("user", v.UserID)
		if u := users[v.UserID]; u != nil {
			accessHash = u.AccessHash
			name = userDisplayName(u)
			username = u.Username
			phone = u.Phone
			hasEntity = !u.Min
		}
	case *tg.PeerChat:
		peerType = "chat"
		peerID = v.ChatID
		chatID = canonicalChatID("chat", v.ChatID)
		isGroup = true
		if ch := chats[v.ChatID]; ch != nil {
			name = ch.Title
			hasEntity = true
		}
	case *tg.PeerChannel:
		peerType = "channel"
		peerID = v.ChannelID
		chatID = canonicalChatID("channel", v.ChannelID)
		if ch := chans[v.ChannelID]; ch != nil {
			accessHash = ch.AccessHash
			name = ch.Title
			username = ch.Username
			isGroup = ch.Megagroup
			isChannel = ch.Broadcast
			hasEntity = !ch.Min
		}
	}
	return
}

func (c *TGClient) handleIncomingMessage(e tg.Entities, mc tg.MessageClass) {
	c.storeTGMessage(e, mc, true)
}

func (c *TGClient) storeTGMessage(e tg.Entities, mc tg.MessageClass, live bool) {
	msg, ok := mc.(*tg.Message)
	if !ok || msg == nil {
		return
	}
	for _, u := range e.Users {
		c.cacheUser(u)
	}
	chatID, peerType, peerID, accessHash, chatName, uname, phone, isGroup, isChannel, hasEntity := peerMetaFromMaps(msg.PeerID, e.Users, e.Chats, e.Channels)
	if chatID == "" {
		return
	}
	if chatName == "" {
		if existing, err := c.msgStore.GetChat(chatID); err == nil && existing != nil {
			chatName = existing.Name
			isGroup = existing.IsGroup
			isChannel = existing.IsChannel
		}
	}
	_ = c.msgStore.UpsertChat(Chat{
		ChatID:           chatID,
		PeerType:         peerType,
		PeerID:           peerID,
		AccessHash:       accessHash,
		Name:             chatName,
		Username:         uname,
		Phone:            phone,
		IsGroup:          isGroup,
		IsChannel:        isChannel,
		LastMessageTime:  int64(msg.Date),
		UnreadCount:      -1,
		PreserveUsername: !hasEntity,
	})

	senderID, senderName := "", ""
	if msg.Out {
		c.mu.RLock()
		senderID = strconv.FormatInt(c.selfID, 10)
		c.mu.RUnlock()
		senderName = "Me"
	} else if msg.FromID != nil {
		sid, _, _, _, sname, _, _, _, _, _ := peerMetaFromMaps(msg.FromID, e.Users, e.Chats, e.Channels)
		senderID, senderName = sid, sname
	} else if peerType == "user" {
		senderID, senderName = chatID, chatName
	} else {
		senderID, senderName = chatID, chatName
	}
	if senderName == "" && senderID != "" {
		if ct, err := c.msgStore.GetContact(senderID); err == nil && ct != nil {
			senderName = ct.DisplayName
		} else {
			senderName = senderID
		}
	}

	mediaType, mimeType, filename, fileSize := inspectMedia(msg.Media)
	content := msg.Message
	caption := ""
	if mediaType != "" && content != "" {
		caption = content
		content = ""
	}
	replyToID := ""
	if rh, ok := msg.GetReplyTo(); ok {
		if rm, ok := rh.(*tg.MessageReplyHeader); ok && rm.ReplyToMsgID > 0 {
			replyToID = strconv.Itoa(rm.ReplyToMsgID)
		}
	}

	m := Message{
		ID:         strconv.Itoa(msg.ID),
		ChatID:     chatID,
		ChatName:   chatName,
		SenderID:   senderID,
		SenderName: senderName,
		Content:    content,
		Caption:    caption,
		Timestamp:  int64(msg.Date),
		IsFromMe:   msg.Out,
		MediaType:  mediaType,
		MimeType:   mimeType,
		Filename:   filename,
		FileSize:   fileSize,
		ReplyToID:  replyToID,
	}
	_ = c.msgStore.UpsertMessage(m)
	if live {
		if !msg.Out {
			_ = c.msgStore.IncrementUnread(chatID, 1, int64(msg.Date))
		}
		if c.onEvent != nil {
			txt := content
			if txt == "" {
				txt = caption
			}
			selfIDStr := ""
			if c.selfID != 0 {
				selfIDStr = strconv.FormatInt(c.selfID, 10)
			}
			isSelfChat := !isGroup && !isChannel && selfIDStr != "" && chatID == selfIDStr
			isSoloGroup := false
			if isGroup {
				switch p := msg.PeerID.(type) {
				case *tg.PeerChat:
					if ch, ok := e.Chats[p.ChatID]; ok && ch != nil && ch.ParticipantsCount == 1 {
						isSoloGroup = true
					}
				case *tg.PeerChannel:
					if ch, ok := e.Channels[p.ChannelID]; ok && ch != nil {
						if cnt, ok := ch.GetParticipantsCount(); ok && cnt == 1 {
							isSoloGroup = true
						}
					}
				}
			}
			if msg.Out {
				if c.echo.ConsumeIfEcho(chatID, m.ID, txt) {
					return
				}
				trimmed := strings.TrimSpace(txt)
				if !isSelfChat && !isSoloGroup && !strings.HasPrefix(trimmed, "@") && !strings.HasPrefix(trimmed, "/") {
					return
				}
			}
			evType := "message.dm"
			if msg.Out {
				evType = "message.self"
			} else if isChannel {
				evType = "message.channel"
			} else if isGroup {
				if msg.Mentioned {
					evType = "message.mention"
				} else {
					evType = "message.group"
				}
			}
			c.onEvent(IncomingEvent{
				EventType:   evType,
				ChatID:      chatID,
				ChatName:    chatName,
				SenderID:    senderID,
				SenderName:  senderName,
				MessageID:   m.ID,
				Text:        txt,
				MediaType:   mediaType,
				Filename:    filename,
				TimestampMs: int64(msg.Date) * 1000,
				IsGroup:     isGroup,
				IsFromMe:    msg.Out,
				IsSelfChat:  isSelfChat,
				MentionedMe: msg.Mentioned,
			})
		}
	}
}

func inspectMedia(media tg.MessageMediaClass) (mediaType, mimeType, filename string, size int64) {
	if media == nil {
		return "", "", "", 0
	}
	switch m := media.(type) {
	case *tg.MessageMediaPhoto:
		return "image", "image/jpeg", "", 0
	case *tg.MessageMediaDocument:
		doc, ok := m.Document.(*tg.Document)
		if !ok || doc == nil {
			return "document", "application/octet-stream", "", 0
		}
		mimeType = doc.MimeType
		size = doc.Size
		mediaType = "document"
		for _, a := range doc.Attributes {
			switch attr := a.(type) {
			case *tg.DocumentAttributeFilename:
				filename = attr.FileName
			case *tg.DocumentAttributeSticker:
				mediaType = "sticker"
			case *tg.DocumentAttributeVideo:
				mediaType = "video"
			case *tg.DocumentAttributeAudio:
				mediaType = "audio"
			case *tg.DocumentAttributeAnimated:
				mediaType = "video"
			}
		}
		if mediaType == "document" {
			if strings.HasPrefix(mimeType, "image/") {
				mediaType = "image"
			} else if strings.HasPrefix(mimeType, "video/") {
				mediaType = "video"
			} else if strings.HasPrefix(mimeType, "audio/") {
				mediaType = "audio"
			}
		}
		return mediaType, mimeType, filename, size
	}
	return "", "", "", 0
}

func (c *TGClient) resolveInputPeer(ctx context.Context, recipient string) (chatID, displayName string, peer tg.InputPeerClass, err error) {
	chatID, displayName, err = c.msgStore.ResolveChatOrContact(recipient)
	if err != nil {
		// If it's an @username not yet cached locally, resolve via Telegram API.
		raw := strings.TrimSpace(recipient)
		if strings.HasPrefix(raw, "@") {
			api, aerr := c.getAPI()
			if aerr == nil {
				uname := strings.TrimPrefix(raw, "@")
				if resolved, rerr := api.ContactsResolveUsername(ctx, &tg.ContactsResolveUsernameRequest{Username: uname}); rerr == nil {
					for _, uc := range resolved.Users {
						if u, ok := uc.(*tg.User); ok {
							c.cacheUser(u)
						}
					}
					for _, cc := range resolved.Chats {
						if ch, ok := cc.(*tg.Channel); ok {
							_ = c.msgStore.UpsertChat(Chat{
								ChatID:           canonicalChatID("channel", ch.ID),
								PeerType:         "channel",
								PeerID:           ch.ID,
								AccessHash:       ch.AccessHash,
								Name:             ch.Title,
								Username:         ch.Username,
								IsGroup:          ch.Megagroup,
								IsChannel:        ch.Broadcast,
								PreserveUsername: ch.Min && ch.Username == "",
							})
						}
					}
					chatID, displayName, err = c.msgStore.ResolveChatOrContact(raw)
				}
			}
		}
		if err != nil {
			return "", "", nil, err
		}
	}

	if chat, gerr := c.msgStore.GetChat(chatID); gerr == nil && chat != nil {
		switch chat.PeerType {
		case "chat":
			return chatID, displayName, &tg.InputPeerChat{ChatID: chat.PeerID}, nil
		case "channel":
			return chatID, displayName, &tg.InputPeerChannel{ChannelID: chat.PeerID, AccessHash: chat.AccessHash}, nil
		default:
			return chatID, displayName, &tg.InputPeerUser{UserID: chat.PeerID, AccessHash: chat.AccessHash}, nil
		}
	}
	if ct, cerr := c.msgStore.GetContact(chatID); cerr == nil && ct != nil {
		uid, _ := strconv.ParseInt(ct.UserID, 10, 64)
		return chatID, displayName, &tg.InputPeerUser{UserID: uid, AccessHash: ct.AccessHash}, nil
	}
	// Fallback from numeric chat_id when not cached.
	if strings.HasPrefix(chatID, "-100") {
		cid, _ := strconv.ParseInt(strings.TrimPrefix(chatID, "-100"), 10, 64)
		return chatID, displayName, &tg.InputPeerChannel{ChannelID: cid}, nil
	}
	if n, nerr := strconv.ParseInt(chatID, 10, 64); nerr == nil {
		if n < 0 {
			return chatID, displayName, &tg.InputPeerChat{ChatID: -n}, nil
		}
		return chatID, displayName, &tg.InputPeerUser{UserID: n}, nil
	}
	return "", "", nil, fmt.Errorf("cannot construct Telegram peer for %q", recipient)
}

func randomInt64() int64 {
	var b [8]byte
	_, _ = rand.Read(b[:])
	v := int64(binary.LittleEndian.Uint64(b[:]))
	if v == 0 {
		return time.Now().UnixNano()
	}
	return v
}

func extractSentMessageID(u tg.UpdatesClass) int {
	switch v := u.(type) {
	case *tg.UpdateShortSentMessage:
		return v.ID
	case *tg.Updates:
		for _, upd := range v.Updates {
			switch m := upd.(type) {
			case *tg.UpdateMessageID:
				return m.ID
			case *tg.UpdateNewMessage:
				if msg, ok := m.Message.(*tg.Message); ok {
					return msg.ID
				}
			case *tg.UpdateNewChannelMessage:
				if msg, ok := m.Message.(*tg.Message); ok {
					return msg.ID
				}
			}
		}
	}
	return 0
}

func (c *TGClient) SendMessage(ctx context.Context, recipient, text, replyToID string) (map[string]any, error) {
	if strings.TrimSpace(text) == "" {
		return nil, fmt.Errorf("text is required")
	}
	api, err := c.getAPI()
	if err != nil {
		return nil, err
	}
	chatID, displayName, peer, err := c.resolveInputPeer(ctx, recipient)
	if err != nil {
		return nil, err
	}
	if err := c.limiter.Allow(chatID); err != nil {
		return nil, err
	}

	req := &tg.MessagesSendMessageRequest{
		Peer:     peer,
		Message:  text,
		RandomID: randomInt64(),
	}
	if rid, rerr := strconv.Atoi(strings.TrimSpace(replyToID)); rerr == nil && rid > 0 {
		req.SetReplyTo(&tg.InputReplyToMessage{ReplyToMsgID: rid})
	}
	c.echo.RememberPending(chatID, text)
	res, err := api.MessagesSendMessage(ctx, req)
	if err != nil {
		if isAuthRevokedError(err) {
			c.HandleAuthLost()
		}
		return nil, err
	}
	msgID := extractSentMessageID(res)
	if msgID > 0 {
		c.echo.RememberID(chatID, strconv.Itoa(msgID))
	}
	now := time.Now().Unix()
	if msgID > 0 {
		_ = c.msgStore.UpsertMessage(Message{
			ID:         strconv.Itoa(msgID),
			ChatID:     chatID,
			ChatName:   displayName,
			SenderID:   strconv.FormatInt(c.selfID, 10),
			SenderName: "Me",
			Content:    text,
			Timestamp:  now,
			IsFromMe:   true,
			ReplyToID:  replyToID,
		})
	}
	return map[string]any{
		"chat_id":    chatID,
		"message_id": strconv.Itoa(msgID),
		"timestamp":  now,
	}, nil
}

func classifyUpload(filename string, head []byte, asDocument bool) (kind, cleanName, mimeType string) {
	cleanName = filepath.Base(filename)
	mimeType = mime.TypeByExtension(strings.ToLower(filepath.Ext(cleanName)))
	if mimeType == "" && len(head) > 0 {
		mimeType = http.DetectContentType(head)
	}
	if mimeType == "" {
		mimeType = "application/octet-stream"
	}
	if asDocument {
		return "document", cleanName, mimeType
	}
	switch {
	case strings.HasPrefix(mimeType, "image/") && !strings.Contains(mimeType, "svg"):
		return "image", cleanName, mimeType
	case strings.HasPrefix(mimeType, "video/"):
		return "video", cleanName, mimeType
	case strings.HasPrefix(mimeType, "audio/"):
		return "audio", cleanName, mimeType
	default:
		return "document", cleanName, mimeType
	}
}

func (c *TGClient) SendFile(ctx context.Context, recipient, filePath, caption, filename, replyToID string, asDocument bool) (map[string]any, error) {
	if strings.TrimSpace(filePath) == "" {
		return nil, fmt.Errorf("file_path is required")
	}
	info, err := os.Stat(filePath)
	if err != nil {
		return nil, fmt.Errorf("cannot read file %q: %w", filePath, err)
	}
	if info.IsDir() {
		return nil, fmt.Errorf("%q is a directory, not a file", filePath)
	}
	api, err := c.getAPI()
	if err != nil {
		return nil, err
	}
	chatID, displayName, peer, err := c.resolveInputPeer(ctx, recipient)
	if err != nil {
		return nil, err
	}
	if err := c.limiter.Allow(chatID); err != nil {
		return nil, err
	}

	f, err := os.Open(filePath)
	if err != nil {
		return nil, err
	}
	head := make([]byte, 512)
	n, _ := f.Read(head)
	_ = f.Close()

	useName := strings.TrimSpace(filename)
	if useName == "" {
		useName = filepath.Base(filePath)
	}
	kind, cleanName, mimeType := classifyUpload(useName, head[:n], asDocument)

	up, err := uploader.NewUploader(api).FromPath(ctx, filePath)
	if err != nil {
		if isAuthRevokedError(err) {
			c.HandleAuthLost()
		}
		return nil, fmt.Errorf("upload failed: %w", err)
	}

	var media tg.InputMediaClass
	if kind == "image" {
		media = &tg.InputMediaUploadedPhoto{File: up}
	} else {
		attrs := []tg.DocumentAttributeClass{&tg.DocumentAttributeFilename{FileName: cleanName}}
		if kind == "audio" {
			attrs = append(attrs, &tg.DocumentAttributeAudio{})
		} else if kind == "video" {
			attrs = append(attrs, &tg.DocumentAttributeVideo{})
		}
		media = &tg.InputMediaUploadedDocument{
			File:       up,
			MimeType:   mimeType,
			Attributes: attrs,
		}
	}

	req := &tg.MessagesSendMediaRequest{
		Peer:     peer,
		Media:    media,
		Message:  caption,
		RandomID: randomInt64(),
	}
	if rid, rerr := strconv.Atoi(strings.TrimSpace(replyToID)); rerr == nil && rid > 0 {
		req.SetReplyTo(&tg.InputReplyToMessage{ReplyToMsgID: rid})
	}
	c.echo.RememberPending(chatID, caption)
	res, err := api.MessagesSendMedia(ctx, req)
	if err != nil {
		if isAuthRevokedError(err) {
			c.HandleAuthLost()
		}
		return nil, err
	}
	msgID := extractSentMessageID(res)
	if msgID > 0 {
		c.echo.RememberID(chatID, strconv.Itoa(msgID))
	}
	now := time.Now().Unix()
	if msgID > 0 {
		_ = c.msgStore.UpsertMessage(Message{
			ID:         strconv.Itoa(msgID),
			ChatID:     chatID,
			ChatName:   displayName,
			SenderID:   strconv.FormatInt(c.selfID, 10),
			SenderName: "Me",
			Caption:    caption,
			Timestamp:  now,
			IsFromMe:   true,
			MediaType:  kind,
			MimeType:   mimeType,
			Filename:   cleanName,
			FileSize:   info.Size(),
			ReplyToID:  replyToID,
			LocalPath:  filePath,
		})
	}
	return map[string]any{
		"chat_id":    chatID,
		"message_id": strconv.Itoa(msgID),
		"filename":   cleanName,
		"mime_type":  mimeType,
		"size":       info.Size(),
	}, nil
}

func (c *TGClient) SendReaction(ctx context.Context, chatInput, msgIDStr, emoji string) (map[string]any, error) {
	msgID, err := strconv.Atoi(strings.TrimSpace(msgIDStr))
	if err != nil || msgID <= 0 {
		return nil, fmt.Errorf("invalid message_id %q", msgIDStr)
	}
	api, err := c.getAPI()
	if err != nil {
		return nil, err
	}
	chatID, _, peer, err := c.resolveInputPeer(ctx, chatInput)
	if err != nil {
		return nil, err
	}
	if err := c.limiter.Allow(chatID); err != nil {
		return nil, err
	}

	req := &tg.MessagesSendReactionRequest{
		Peer:  peer,
		MsgID: msgID,
	}
	if em := strings.TrimSpace(emoji); em != "" {
		req.SetReaction([]tg.ReactionClass{&tg.ReactionEmoji{Emoticon: em}})
	} else {
		req.SetReaction([]tg.ReactionClass{})
	}
	if _, err := api.MessagesSendReaction(ctx, req); err != nil {
		if isAuthRevokedError(err) {
			c.HandleAuthLost()
		}
		return nil, err
	}
	return map[string]any{
		"chat_id":    chatID,
		"message_id": msgIDStr,
		"emoji":      emoji,
		"ok":         true,
	}, nil
}

func (c *TGClient) DownloadMedia(ctx context.Context, chatInput, msgIDStr string) (map[string]any, error) {
	msgID, err := strconv.Atoi(strings.TrimSpace(msgIDStr))
	if err != nil || msgID <= 0 {
		return nil, fmt.Errorf("invalid message_id %q", msgIDStr)
	}
	api, err := c.getAPI()
	if err != nil {
		return nil, err
	}
	chatID, _, peer, err := c.resolveInputPeer(ctx, chatInput)
	if err != nil {
		return nil, err
	}

	var res tg.MessagesMessagesClass
	if ch, isCh := peer.(*tg.InputPeerChannel); isCh {
		res, err = api.ChannelsGetMessages(ctx, &tg.ChannelsGetMessagesRequest{
			Channel: &tg.InputChannel{ChannelID: ch.ChannelID, AccessHash: ch.AccessHash},
			ID:      []tg.InputMessageClass{&tg.InputMessageID{ID: msgID}},
		})
	} else {
		res, err = api.MessagesGetMessages(ctx, []tg.InputMessageClass{&tg.InputMessageID{ID: msgID}})
	}
	if err != nil {
		if isAuthRevokedError(err) {
			c.HandleAuthLost()
		}
		return nil, err
	}

	var msg *tg.Message
	switch v := res.(type) {
	case *tg.MessagesMessages:
		for _, mc := range v.Messages {
			if m, ok := mc.(*tg.Message); ok && m.ID == msgID {
				msg = m
				break
			}
		}
	case *tg.MessagesMessagesSlice:
		for _, mc := range v.Messages {
			if m, ok := mc.(*tg.Message); ok && m.ID == msgID {
				msg = m
				break
			}
		}
	case *tg.MessagesChannelMessages:
		for _, mc := range v.Messages {
			if m, ok := mc.(*tg.Message); ok && m.ID == msgID {
				msg = m
				break
			}
		}
	}
	if msg == nil || msg.Media == nil {
		return nil, errors.New("message has no downloadable media")
	}

	var loc tg.InputFileLocationClass
	mimeType := "application/octet-stream"
	filename := ""

	switch med := msg.Media.(type) {
	case *tg.MessageMediaPhoto:
		photo, ok := med.Photo.(*tg.Photo)
		if !ok || photo == nil {
			return nil, errors.New("photo media unavailable")
		}
		thumb := bestPhotoSizeType(photo.Sizes)
		loc = &tg.InputPhotoFileLocation{
			ID:            photo.ID,
			AccessHash:    photo.AccessHash,
			FileReference: photo.FileReference,
			ThumbSize:     thumb,
		}
		mimeType = "image/jpeg"
		filename = fmt.Sprintf("photo_%d.jpg", photo.ID)
	case *tg.MessageMediaDocument:
		doc, ok := med.Document.(*tg.Document)
		if !ok || doc == nil {
			return nil, errors.New("document media unavailable")
		}
		loc = &tg.InputDocumentFileLocation{
			ID:            doc.ID,
			AccessHash:    doc.AccessHash,
			FileReference: doc.FileReference,
		}
		if doc.MimeType != "" {
			mimeType = doc.MimeType
		}
		for _, a := range doc.Attributes {
			if fn, ok := a.(*tg.DocumentAttributeFilename); ok && fn.FileName != "" {
				filename = filepath.Base(fn.FileName)
			}
		}
		if filename == "" {
			ext := ".bin"
			if exts, _ := mime.ExtensionsByType(mimeType); len(exts) > 0 {
				ext = exts[0]
			}
			filename = fmt.Sprintf("file_%d%s", doc.ID, ext)
		}
	default:
		return nil, errors.New("unsupported media type")
	}

	if err := os.MkdirAll(mediaDirPath(c.dataDir), 0o700); err != nil {
		return nil, err
	}
	safeName := sanitizeFilename(fmt.Sprintf("%s_%d_%s", chatID, msgID, filename))
	outPath := filepath.Join(mediaDirPath(c.dataDir), safeName)

	if _, err := downloader.NewDownloader().Download(api, loc).ToPath(ctx, outPath); err != nil {
		if isAuthRevokedError(err) {
			c.HandleAuthLost()
		}
		return nil, fmt.Errorf("download failed: %w", err)
	}
	_ = os.Chmod(outPath, 0o600)
	var size int64
	if st, err := os.Stat(outPath); err == nil {
		size = st.Size()
	}
	_ = c.msgStore.UpdateMessageLocalPath(chatID, msgIDStr, outPath)
	return map[string]any{
		"chat_id":    chatID,
		"message_id": msgIDStr,
		"local_path": outPath,
		"mime_type":  mimeType,
		"filename":   filename,
		"size":       size,
	}, nil
}

func bestPhotoSizeType(sizes []tg.PhotoSizeClass) string {
	best := "y"
	bestArea := -1
	for _, sc := range sizes {
		switch s := sc.(type) {
		case *tg.PhotoSize:
			if area := s.W * s.H; area > bestArea {
				bestArea = area
				best = s.Type
			}
		case *tg.PhotoSizeProgressive:
			if area := s.W * s.H; area > bestArea {
				bestArea = area
				best = s.Type
			}
		}
	}
	return best
}

func sanitizeFilename(s string) string {
	var b strings.Builder
	for _, r := range s {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '_' || r == '-':
			b.WriteRune(r)
		default:
			b.WriteByte('_')
		}
	}
	out := strings.Trim(b.String(), ".")
	if out == "" {
		return "media.bin"
	}
	return out
}
