package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sync"
	"time"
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
	store        *Store
	sender       *Sender
	emitEvents   bool
	pollInterval time.Duration
	out          io.Writer
	writeMu      sync.Mutex
}

func NewMCPServer(store *Store, sender *Sender, emitEvents bool, out io.Writer) *MCPServer {
	if sender == nil {
		sender = NewSender(store, nil)
	}
	return &MCPServer{
		store:        store,
		sender:       sender,
		emitEvents:   emitEvents,
		pollInterval: 1500 * time.Millisecond,
		out:          out,
	}
}

func (s *MCPServer) sendLine(v any) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return
	}
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	_, _ = s.out.Write(buf.Bytes())
}

func (s *MCPServer) EmitIncomingEvent(ev IncomingEvent) {
	if !s.emitEvents {
		return
	}
	s.sendLine(map[string]any{
		"jsonrpc": "2.0",
		"method":  "notifications/diri/imessage_event",
		"params":  ev,
	})
}

func (s *MCPServer) pollEventsLoop(ctx context.Context) {
	interval := s.pollInterval
	if interval <= 0 {
		interval = 1500 * time.Millisecond
	}
	cursor, err := s.store.MaxMessageRowID()
	hasCursor := err == nil

	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if !hasCursor {
				if c, cerr := s.store.MaxMessageRowID(); cerr == nil {
					cursor = c
					hasCursor = true
				}
				continue
			}
			evs, next, perr := s.store.PollEventsSince(cursor, true, s.sender.echo)
			if perr != nil {
				continue
			}
			cursor = next
			for _, ev := range evs {
				s.EmitIncomingEvent(ev)
			}
		}
	}
}

func (s *MCPServer) Serve(ctx context.Context, in io.Reader) error {
	serveCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	var pollWG sync.WaitGroup
	if s.emitEvents {
		pollWG.Add(1)
		go func() {
			defer pollWG.Done()
			s.pollEventsLoop(serveCtx)
		}()
	}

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
			s.handleRequest(serveCtx, r)
		}(req)
	}
	cancel()
	wg.Wait()
	pollWG.Wait()
	return sc.Err()
}

func (s *MCPServer) handleRequest(ctx context.Context, req rpcRequest) {
	switch req.Method {
	case "initialize":
		if ok, msg := CheckAccessible(s.store.dbPath); !ok {
			s.sendError(req.ID, -32001, msg)
			return
		}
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
				"name":    "diri-imessage",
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
		res, err := s.store.ResolveRecipient(p.Recipient)
		if err != nil {
			s.sendError(req.ID, -32602, err.Error())
			return
		}
		s.sendResult(req.ID, map[string]any{
			"id":           res.ID,
			"handle":       res.Handle,
			"display_name": res.DisplayName,
			"is_group":     res.IsGroup,
		})
	case "tools/list":
		if ok, msg := CheckAccessible(s.store.dbPath); !ok {
			s.sendError(req.ID, -32001, msg)
			return
		}
		s.sendResult(req.ID, map[string]any{"tools": imessageTools()})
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
	s, _ := v.(string)
	return s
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
	switch name {
	case "list_chats":
		chats, err := s.store.ListChats(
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
		return s.store.GetChat(strArg(args, "chat_id"))

	case "search_contacts":
		contacts, err := s.store.SearchContacts(strArg(args, "query"), intArg(args, "limit", 25))
		if err != nil {
			return nil, err
		}
		return map[string]any{"contacts": contacts, "count": len(contacts)}, nil

	case "list_messages":
		msgs, err := s.store.ListMessages(
			strArg(args, "chat_id"),
			int64Arg(args, "before"),
			int64Arg(args, "after"),
			strArg(args, "sender"),
			boolArg(args, "has_attachments"),
			intArg(args, "limit", 30),
		)
		if err != nil {
			return nil, err
		}
		return map[string]any{"messages": msgs, "count": len(msgs)}, nil

	case "search_messages":
		msgs, err := s.store.SearchMessages(
			strArg(args, "query"),
			strArg(args, "chat_id"),
			strArg(args, "sender"),
			boolArg(args, "has_attachments"),
			int64Arg(args, "after"),
			int64Arg(args, "before"),
			intArg(args, "limit", 30),
		)
		if err != nil {
			return nil, err
		}
		return map[string]any{"messages": msgs, "count": len(msgs)}, nil

	case "get_message_context":
		before, target, after, err := s.store.GetMessageContext(
			strArg(args, "chat_id"),
			strArg(args, "message_id"),
			intArg(args, "before", 5),
			intArg(args, "after", 5),
		)
		if err != nil {
			return nil, err
		}
		return map[string]any{"before": before, "message": target, "after": after}, nil

	case "get_attachment":
		return s.store.GetAttachment(strArg(args, "message_id"), strArg(args, "attachment_id"))

	case "send_message":
		return s.sender.SendMessage(ctx, strArg(args, "recipient"), strArg(args, "text"))

	case "send_file":
		return s.sender.SendFile(ctx, strArg(args, "recipient"), strArg(args, "file_path"), strArg(args, "caption"))

	default:
		return nil, fmt.Errorf("unknown tool: %s", name)
	}
}

func imessageTools() []map[string]any {
	return []map[string]any{
		{
			"name":        "list_chats",
			"description": "List recent iMessage/SMS chats (DMs and groups) with last message preview and unread count.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"query":       map[string]any{"type": "string", "description": "Filter by chat name, contact name, phone, or email."},
					"limit":       map[string]any{"type": "integer", "description": "Max chats to return (default 30, max 200)."},
					"offset":      map[string]any{"type": "integer", "description": "Pagination offset."},
					"unread_only": map[string]any{"type": "boolean", "description": "Only return chats with unread messages."},
				},
			},
		},
		{
			"name":        "get_chat",
			"description": "Get metadata and participants for one iMessage chat by chat_id, phone number, email, or unambiguous name.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"chat_id": map[string]any{"type": "string", "description": "Chat GUID, chat_identifier, phone number, email, or unambiguous name."},
				},
				"required": []string{"chat_id"},
			},
		},
		{
			"name":        "search_contacts",
			"description": "Search local macOS Contacts and iMessage handles by name, phone number, or email.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"query": map[string]any{"type": "string", "description": "Name, phone, or email substring."},
					"limit": map[string]any{"type": "integer", "description": "Max contacts (default 25, max 200)."},
				},
			},
		},
		{
			"name":        "list_messages",
			"description": "List iMessage/SMS messages in a chat (or across all chats), newest first.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"chat_id":         map[string]any{"type": "string", "description": "Chat GUID, phone, email, or unambiguous name."},
					"before":          map[string]any{"type": "integer", "description": "Unix timestamp ceiling (exclusive)."},
					"after":           map[string]any{"type": "integer", "description": "Unix timestamp floor (exclusive)."},
					"sender":          map[string]any{"type": "string", "description": "Filter by sender name, handle, or 'me'."},
					"has_attachments": map[string]any{"type": "boolean", "description": "Only messages with attachments."},
					"limit":           map[string]any{"type": "integer", "description": "Max messages (default 30, max 200)."},
				},
			},
		},
		{
			"name":        "search_messages",
			"description": "Search across local iMessage/SMS history (decoded message text, attachment names, senders, and chat names).",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"query":           map[string]any{"type": "string", "description": "Words to search for."},
					"chat_id":         map[string]any{"type": "string", "description": "Optional chat GUID, phone, email, or unambiguous name."},
					"sender":          map[string]any{"type": "string", "description": "Optional sender filter."},
					"has_attachments": map[string]any{"type": "boolean", "description": "Only messages with attachments."},
					"after":           map[string]any{"type": "integer", "description": "Unix timestamp start."},
					"before":          map[string]any{"type": "integer", "description": "Unix timestamp end."},
					"limit":           map[string]any{"type": "integer", "description": "Max results (default 30, max 100)."},
				},
			},
		},
		{
			"name":        "get_message_context",
			"description": "Get messages immediately before and after a specific iMessage.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"chat_id":    map[string]any{"type": "string"},
					"message_id": map[string]any{"type": "string", "description": "Message GUID or numeric ROWID."},
					"before":     map[string]any{"type": "integer", "description": "Messages before (default 5)."},
					"after":      map[string]any{"type": "integer", "description": "Messages after (default 5)."},
				},
				"required": []string{"chat_id", "message_id"},
			},
		},
		{
			"name":        "get_attachment",
			"description": "Get verified local file path, MIME type, filename, and size for an iMessage attachment.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"message_id":    map[string]any{"type": "string", "description": "Message GUID or numeric ROWID."},
					"attachment_id": map[string]any{"type": "string", "description": "Attachment ROWID or GUID."},
				},
			},
		},
		{
			"name":        "send_message",
			"description": "Send an iMessage/SMS via Messages.app to a chat GUID, phone number, email, or unambiguous contact name.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"recipient": map[string]any{"type": "string", "description": "Chat GUID, phone number, email, or unambiguous contact/chat name."},
					"text":      map[string]any{"type": "string", "description": "Message text."},
				},
				"required": []string{"recipient", "text"},
			},
		},
		{
			"name":        "send_file",
			"description": "Send a local file via Messages.app with an optional caption.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"recipient": map[string]any{"type": "string", "description": "Chat GUID, phone number, email, or unambiguous contact/chat name."},
					"file_path": map[string]any{"type": "string", "description": "Absolute path to the local file to send."},
					"caption":   map[string]any{"type": "string", "description": "Optional caption text sent after the file."},
				},
				"required": []string{"recipient", "file_path"},
			},
		},
	}
}

func emitJSONStdout(v map[string]any) {
	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(v)
}
