package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sync"
)

const (
	MCPProtocolVersion = "2025-06-18"
	ServerVersion      = "0.1.0"
)

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

type MCPServer struct {
	client     *TGClient
	emitEvents bool
	out        io.Writer
	writeMu    sync.Mutex
}

func NewMCPServer(client *TGClient, emitEvents bool, out io.Writer) *MCPServer {
	return &MCPServer{
		client:     client,
		emitEvents: emitEvents,
		out:        out,
	}
}

func (s *MCPServer) sendLine(v any) {
	b, err := json.Marshal(v)
	if err != nil {
		return
	}
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	_, _ = s.out.Write(append(b, '\n'))
}

func (s *MCPServer) EmitIncomingEvent(ev IncomingEvent) {
	if !s.emitEvents {
		return
	}
	s.sendLine(map[string]any{
		"jsonrpc": "2.0",
		"method":  "notifications/diri/telegram_event",
		"params":  ev,
	})
}

func (s *MCPServer) Serve(ctx context.Context, in io.Reader) error {
	sc := bufio.NewScanner(in)
	sc.Buffer(make([]byte, 64*1024), 16*1024*1024)
	var wg sync.WaitGroup
	for sc.Scan() {
		line := sc.Bytes()
		if len(line) == 0 {
			continue
		}
		var req rpcRequest
		if err := json.Unmarshal(line, &req); err != nil {
			continue
		}
		if req.Method == "" {
			continue
		}
		if len(req.ID) == 0 || string(req.ID) == "null" {
			continue // notification
		}
		wg.Add(1)
		go func(r rpcRequest) {
			defer wg.Done()
			s.handleRequest(ctx, r)
		}(req)
	}
	wg.Wait()
	return sc.Err()
}

func (s *MCPServer) handleRequest(ctx context.Context, req rpcRequest) {
	switch req.Method {
	case "initialize":
		var p struct {
			ProtocolVersion string `json:"protocolVersion"`
		}
		_ = json.Unmarshal(req.Params, &p)
		ver := p.ProtocolVersion
		switch ver {
		case "2024-11-05", "2025-03-26", "2025-06-18":
		default:
			ver = MCPProtocolVersion
		}
		s.sendResult(req.ID, map[string]any{
			"protocolVersion": ver,
			"capabilities": map[string]any{
				"tools": map[string]any{"listChanged": false},
			},
			"serverInfo": map[string]any{
				"name":    "diri-telegram",
				"version": ServerVersion,
			},
		})
	case "ping":
		s.sendResult(req.ID, map[string]any{})
	case "diri/resolve_recipient":
		var p struct {
			Recipient string `json:"recipient"`
		}
		if err := json.Unmarshal(req.Params, &p); err != nil {
			s.sendError(req.ID, -32602, "invalid params")
			return
		}
		if s.client == nil || !s.client.IsPaired() || s.client.msgStore == nil {
			s.sendError(req.ID, -32001, "Telegram is not signed in. Open Diri → Settings → MCP servers and scan the QR code.")
			return
		}
		chatID, display, err := s.client.msgStore.ResolveChatOrContact(p.Recipient)
		if err != nil {
			s.sendError(req.ID, -32602, err.Error())
			return
		}
		s.sendResult(req.ID, map[string]any{
			"chat_id":      chatID,
			"display_name": display,
		})
	case "tools/list":
		s.sendResult(req.ID, map[string]any{"tools": telegramTools()})
	case "tools/call":
		var p struct {
			Name      string         `json:"name"`
			Arguments map[string]any `json:"arguments"`
		}
		if err := json.Unmarshal(req.Params, &p); err != nil {
			s.sendError(req.ID, -32602, "invalid tool call params")
			return
		}
		if p.Arguments == nil {
			p.Arguments = map[string]any{}
		}
		res, err := s.callTool(ctx, p.Name, p.Arguments)
		if err != nil {
			s.sendToolText(req.ID, err.Error(), true)
			return
		}
		b, _ := json.Marshal(res)
		s.sendToolText(req.ID, string(b), false)
	default:
		s.sendError(req.ID, -32601, fmt.Sprintf("method not found: %s", req.Method))
	}
}

func (s *MCPServer) sendResult(id json.RawMessage, result any) {
	s.sendLine(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"result":  result,
	})
}

func (s *MCPServer) sendError(id json.RawMessage, code int, msg string) {
	s.sendLine(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"error":   map[string]any{"code": code, "message": msg},
	})
}

func (s *MCPServer) sendToolText(id json.RawMessage, text string, isError bool) {
	s.sendResult(id, map[string]any{
		"content": []map[string]any{{"type": "text", "text": text}},
		"isError": isError,
	})
}

func strArg(m map[string]any, key string) string {
	v, ok := m[key]
	if !ok || v == nil {
		return ""
	}
	switch x := v.(type) {
	case string:
		return x
	case float64:
		return fmt.Sprintf("%.0f", x)
	case int64:
		return fmt.Sprintf("%d", x)
	case int:
		return fmt.Sprintf("%d", x)
	}
	return ""
}

func intArg(m map[string]any, key string, def int) int {
	v, ok := m[key]
	if !ok || v == nil {
		return def
	}
	switch n := v.(type) {
	case float64:
		return int(n)
	case int:
		return n
	}
	return def
}

func int64Arg(m map[string]any, key string) int64 {
	v, ok := m[key]
	if !ok || v == nil {
		return 0
	}
	switch n := v.(type) {
	case float64:
		return int64(n)
	case int64:
		return n
	case int:
		return int64(n)
	}
	return 0
}

func boolArg(m map[string]any, key string) bool {
	v, ok := m[key]
	if !ok || v == nil {
		return false
	}
	b, _ := v.(bool)
	return b
}

func (s *MCPServer) callTool(ctx context.Context, name string, args map[string]any) (any, error) {
	if s.client == nil || !s.client.IsPaired() {
		return nil, fmt.Errorf("Telegram is not signed in. Open Diri → Settings → MCP servers and scan the QR code.")
	}
	switch name {
	case "list_chats":
		chats, err := s.client.msgStore.ListChats(
			strArg(args, "query"),
			intArg(args, "limit", 30),
			intArg(args, "offset", 0),
			boolArg(args, "unread_only"),
		)
		if err != nil {
			return nil, err
		}
		return map[string]any{"chats": chats, "count": len(chats)}, nil

	case "get_chat":
		chatID, _, err := s.client.msgStore.ResolveChatOrContact(strArg(args, "chat_id"))
		if err != nil {
			return nil, err
		}
		chat, err := s.client.msgStore.GetChat(chatID)
		if err != nil {
			return nil, fmt.Errorf("chat not found: %w", err)
		}
		return chat, nil

	case "search_contacts":
		contacts, err := s.client.msgStore.SearchContacts(strArg(args, "query"), intArg(args, "limit", 25))
		if err != nil {
			return nil, err
		}
		return map[string]any{"contacts": contacts, "count": len(contacts)}, nil

	case "list_messages":
		chatID := strArg(args, "chat_id")
		if chatID != "" {
			resolved, _, err := s.client.msgStore.ResolveChatOrContact(chatID)
			if err != nil {
				return nil, err
			}
			chatID = resolved
		}
		msgs, err := s.client.msgStore.ListMessages(
			chatID,
			int64Arg(args, "before"),
			int64Arg(args, "after"),
			strArg(args, "sender"),
			boolArg(args, "has_media"),
			intArg(args, "limit", 30),
		)
		if err != nil {
			return nil, err
		}
		return map[string]any{"messages": msgs, "count": len(msgs)}, nil

	case "search_messages":
		chatID := strArg(args, "chat_id")
		if chatID != "" {
			resolved, _, err := s.client.msgStore.ResolveChatOrContact(chatID)
			if err != nil {
				return nil, err
			}
			chatID = resolved
		}
		msgs, err := s.client.msgStore.SearchMessages(
			strArg(args, "query"),
			chatID,
			strArg(args, "sender"),
			strArg(args, "media_type"),
			int64Arg(args, "after"),
			int64Arg(args, "before"),
			intArg(args, "limit", 30),
		)
		if err != nil {
			return nil, err
		}
		return map[string]any{"messages": msgs, "count": len(msgs)}, nil

	case "get_message_context":
		chatID, _, err := s.client.msgStore.ResolveChatOrContact(strArg(args, "chat_id"))
		if err != nil {
			return nil, err
		}
		before, target, after, err := s.client.msgStore.GetMessageContext(
			chatID,
			strArg(args, "message_id"),
			intArg(args, "before", 5),
			intArg(args, "after", 5),
		)
		if err != nil {
			return nil, err
		}
		return map[string]any{"before": before, "message": target, "after": after}, nil

	case "download_media":
		return s.client.DownloadMedia(ctx, strArg(args, "chat_id"), strArg(args, "message_id"))

	case "send_message":
		return s.client.SendMessage(
			ctx,
			strArg(args, "recipient"),
			strArg(args, "text"),
			strArg(args, "reply_to_message_id"),
		)

	case "send_file":
		return s.client.SendFile(
			ctx,
			strArg(args, "recipient"),
			strArg(args, "file_path"),
			strArg(args, "caption"),
			strArg(args, "filename"),
			strArg(args, "reply_to_message_id"),
			boolArg(args, "as_document"),
		)

	case "send_reaction":
		return s.client.SendReaction(
			ctx,
			strArg(args, "chat_id"),
			strArg(args, "message_id"),
			strArg(args, "emoji"),
		)

	default:
		return nil, fmt.Errorf("unknown tool: %s", name)
	}
}

func telegramTools() []map[string]any {
	return []map[string]any{
		{
			"name":        "list_chats",
			"description": "List recent Telegram chats (DMs, groups, and channels) with last message preview and unread count.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"query":       map[string]any{"type": "string", "description": "Filter by chat name, @username, or phone."},
					"limit":       map[string]any{"type": "integer", "description": "Max chats to return (default 30, max 200)."},
					"offset":      map[string]any{"type": "integer", "description": "Pagination offset."},
					"unread_only": map[string]any{"type": "boolean", "description": "Only return chats with unread messages."},
				},
			},
		},
		{
			"name":        "get_chat",
			"description": "Get metadata for one Telegram chat by chat_id, @username, phone number, or exact name.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"chat_id": map[string]any{"type": "string", "description": "Chat ID, @username, phone number, or exact chat name."},
				},
				"required": []string{"chat_id"},
			},
		},
		{
			"name":        "search_contacts",
			"description": "Search Telegram contacts by name, @username, or phone number.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"query": map[string]any{"type": "string", "description": "Name, @username, or phone substring."},
					"limit": map[string]any{"type": "integer", "description": "Max contacts (default 25)."},
				},
			},
		},
		{
			"name":        "list_messages",
			"description": "List Telegram messages in a chat (or across all chats), newest first.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"chat_id":   map[string]any{"type": "string", "description": "Chat ID, @username, phone, or exact chat name."},
					"limit":     map[string]any{"type": "integer", "description": "Max messages (default 30, max 200)."},
					"before":    map[string]any{"type": "integer", "description": "Unix timestamp ceiling (exclusive)."},
					"after":     map[string]any{"type": "integer", "description": "Unix timestamp floor (exclusive)."},
					"sender":    map[string]any{"type": "string", "description": "Filter by sender name or ID."},
					"has_media": map[string]any{"type": "boolean", "description": "Only messages with images, videos, audio, or files."},
				},
			},
		},
		{
			"name":        "search_messages",
			"description": "Full-text search across local Telegram message history, captions, filenames, and senders.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"query":      map[string]any{"type": "string", "description": "Words to search for."},
					"chat_id":    map[string]any{"type": "string", "description": "Optional chat ID, @username, phone, or exact chat name."},
					"sender":     map[string]any{"type": "string", "description": "Optional sender filter."},
					"media_type": map[string]any{"type": "string", "enum": []string{"image", "video", "audio", "document", "sticker"}, "description": "Optional media filter."},
					"after":      map[string]any{"type": "integer", "description": "Unix timestamp start."},
					"before":     map[string]any{"type": "integer", "description": "Unix timestamp end."},
					"limit":      map[string]any{"type": "integer", "description": "Max results (default 30, max 100)."},
				},
			},
		},
		{
			"name":        "get_message_context",
			"description": "Get messages immediately before and after a specific Telegram message.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"chat_id":    map[string]any{"type": "string"},
					"message_id": map[string]any{"type": "string"},
					"before":     map[string]any{"type": "integer", "description": "Messages before (default 5)."},
					"after":      map[string]any{"type": "integer", "description": "Messages after (default 5)."},
				},
				"required": []string{"chat_id", "message_id"},
			},
		},
		{
			"name":        "download_media",
			"description": "Download an image, video, voice note, audio file, PDF, zip, or document from a Telegram message to a local file path.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"chat_id":    map[string]any{"type": "string"},
					"message_id": map[string]any{"type": "string"},
				},
				"required": []string{"chat_id", "message_id"},
			},
		},
		{
			"name":        "send_message",
			"description": "Send a text message or reply to a Telegram chat, @username, or phone number.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"recipient":           map[string]any{"type": "string", "description": "Chat ID, @username, phone number, or exact chat name."},
					"text":                map[string]any{"type": "string", "description": "Message text."},
					"reply_to_message_id": map[string]any{"type": "string", "description": "Optional message ID to reply to."},
				},
				"required": []string{"recipient", "text"},
			},
		},
		{
			"name":        "send_file",
			"description": "Send an image, video, audio file, PDF, zip, or any local binary file to a Telegram chat.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"recipient":           map[string]any{"type": "string", "description": "Chat ID, @username, phone number, or exact chat name."},
					"file_path":           map[string]any{"type": "string", "description": "Absolute path to the local file to send."},
					"caption":             map[string]any{"type": "string", "description": "Optional caption."},
					"filename":            map[string]any{"type": "string", "description": "Optional filename shown to recipient."},
					"reply_to_message_id": map[string]any{"type": "string", "description": "Optional message ID to reply to."},
					"as_document":         map[string]any{"type": "boolean", "description": "Send uncompressed as a document attachment even for images/videos."},
				},
				"required": []string{"recipient", "file_path"},
			},
		},
		{
			"name":        "send_reaction",
			"description": "Add (or clear with empty emoji) a reaction on a Telegram message.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"chat_id":    map[string]any{"type": "string"},
					"message_id": map[string]any{"type": "string"},
					"emoji":      map[string]any{"type": "string", "description": "Emoji to react with, or empty string to remove."},
				},
				"required": []string{"chat_id", "message_id", "emoji"},
			},
		},
	}
}

func emitJSONStdout(v map[string]any) {
	b, err := json.Marshal(v)
	if err != nil {
		return
	}
	_, _ = fmt.Fprintln(os.Stdout, string(b))
}
