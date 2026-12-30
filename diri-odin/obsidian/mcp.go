package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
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
	vault      *Vault
	emitEvents bool
	out        io.Writer
	writeMu    sync.Mutex
}

func NewMCPServer(v *Vault, emitEvents bool, out io.Writer) *MCPServer {
	return &MCPServer{
		vault:      v,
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

func (s *MCPServer) EmitObsidianEvent(ev ObsidianEvent) {
	if !s.emitEvents {
		return
	}
	s.sendLine(map[string]any{
		"jsonrpc": "2.0",
		"method":  "notifications/diri/obsidian_event",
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
				"name":    "diri-obsidian",
				"version": ServerVersion,
			},
		})
	case "ping":
		s.sendResult(req.ID, map[string]any{})
	case "diri/resolve_path":
		var p struct {
			Path string `json:"path"`
			Tool string `json:"tool"`
		}
		if err := json.Unmarshal(req.Params, &p); err != nil {
			s.sendError(req.ID, -32602, "invalid params")
			return
		}
		if s.vault == nil {
			s.sendError(req.ID, -32001, "Obsidian vault is not configured.")
			return
		}
		_, rel, exists, err := s.vault.ResolveNoteForTool(p.Tool, p.Path)
		if err != nil {
			s.sendError(req.ID, -32602, err.Error())
			return
		}
		s.sendResult(req.ID, map[string]any{
			"path":   rel,
			"exists": exists,
			"vault":  s.vault.Name,
		})
	case "tools/list":
		s.sendResult(req.ID, map[string]any{"tools": obsidianTools()})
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

func boolArg(m map[string]any, key string) bool {
	v, ok := m[key]
	if !ok || v == nil {
		return false
	}
	b, _ := v.(bool)
	return b
}

func (s *MCPServer) callTool(_ context.Context, name string, args map[string]any) (any, error) {
	if s.vault == nil {
		return nil, fmt.Errorf("Obsidian vault is not configured. Choose an Obsidian vault folder in Settings > MCP servers.")
	}
	switch name {
	case "vault_info":
		return s.vault.VaultInfo()
	case "list_notes":
		notes, total, err := s.vault.ListNotes(
			strArg(args, "folder"),
			strArg(args, "tag"),
			strArg(args, "query"),
			strArg(args, "sort"),
			intArg(args, "limit", 50),
			intArg(args, "offset", 0),
		)
		if err != nil {
			return nil, err
		}
		return map[string]any{"notes": notes, "count": len(notes), "total": total}, nil
	case "read_note":
		return s.vault.ReadNote(strArg(args, "path"))
	case "search_notes":
		hits, err := s.vault.SearchNotes(
			strArg(args, "query"),
			strArg(args, "folder"),
			strArg(args, "tag"),
			intArg(args, "limit", 30),
		)
		if err != nil {
			return nil, err
		}
		return map[string]any{"results": hits, "count": len(hits)}, nil
	case "get_backlinks":
		target, linked, unlinked, err := s.vault.GetBacklinks(strArg(args, "note"))
		if err != nil {
			return nil, err
		}
		return map[string]any{
			"note":              target,
			"backlinks":         linked,
			"unlinked_mentions": unlinked,
		}, nil
	case "list_tags":
		tags, err := s.vault.ListTags(intArg(args, "limit", 100))
		if err != nil {
			return nil, err
		}
		return map[string]any{"tags": tags, "count": len(tags)}, nil
	case "get_daily_note":
		return s.vault.GetDailyNote(strArg(args, "date"))
	case "create_note":
		return s.vault.CreateNote(strArg(args, "path"), strArg(args, "content"), boolArg(args, "overwrite"))
	case "append_note":
		return s.vault.AppendNote(strArg(args, "path"), strArg(args, "content"), strArg(args, "heading"))
	case "patch_note":
		return s.vault.PatchNote(strArg(args, "path"), strArg(args, "find_text"), strArg(args, "replace_text"), boolArg(args, "replace_all"))
	case "delete_note":
		return s.vault.DeleteNote(strArg(args, "path"), boolArg(args, "permanent"))
	default:
		return nil, fmt.Errorf("unknown tool: %s", name)
	}
}

func obsidianTools() []map[string]any {
	return []map[string]any{
		{
			"name":        "vault_info",
			"description": "Summary of the connected Obsidian vault: name, path, markdown note count, folder count, and top tags.",
			"inputSchema": map[string]any{
				"type":       "object",
				"properties": map[string]any{},
			},
		},
		{
			"name":        "list_notes",
			"description": "List markdown notes in the Obsidian vault with path, title, modification time, size, and tags.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"folder": map[string]any{"type": "string", "description": "Optional vault-relative folder prefix."},
					"tag":    map[string]any{"type": "string", "description": "Optional tag filter (with or without #)."},
					"query":  map[string]any{"type": "string", "description": "Optional filename/title substring filter."},
					"sort":   map[string]any{"type": "string", "enum": []string{"mtime", "name", "size"}, "description": "Sort order (default mtime)."},
					"limit":  map[string]any{"type": "integer", "description": "Max notes to return (default 50, max 500)."},
					"offset": map[string]any{"type": "integer", "description": "Pagination offset."},
				},
			},
		},
		{
			"name":        "read_note",
			"description": "Read a markdown note with its YAML frontmatter, outgoing [[wikilinks]], tags, and incoming backlinks. Accepts an exact vault-relative path or an unambiguous note title.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"path": map[string]any{"type": "string", "description": "Vault-relative path (e.g. Projects/Plan.md) or unambiguous note title."},
				},
				"required": []string{"path"},
			},
		},
		{
			"name":        "search_notes",
			"description": "Full-text case-insensitive search across note titles, frontmatter, tags, and markdown body with matched line snippets.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"query":  map[string]any{"type": "string", "description": "Text to search for."},
					"folder": map[string]any{"type": "string", "description": "Optional vault-relative folder filter."},
					"tag":    map[string]any{"type": "string", "description": "Optional tag filter."},
					"limit":  map[string]any{"type": "integer", "description": "Max results (default 30, max 200)."},
				},
				"required": []string{"query"},
			},
		},
		{
			"name":        "get_backlinks",
			"description": "Find all notes linking to a note via [[wikilinks]] plus unlinked mentions of its title or aliases.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"note": map[string]any{"type": "string", "description": "Vault-relative path or unambiguous note title."},
				},
				"required": []string{"note"},
			},
		},
		{
			"name":        "list_tags",
			"description": "List all frontmatter and inline #tags across the vault with note counts.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"limit": map[string]any{"type": "integer", "description": "Max tags (default 100)."},
				},
			},
		},
		{
			"name":        "get_daily_note",
			"description": "Read today's (or a specific YYYY-MM-DD) daily note, honoring .obsidian/daily-notes.json folder and date format when present.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"date": map[string]any{"type": "string", "description": "Optional YYYY-MM-DD date (defaults to today)."},
				},
			},
		},
		{
			"name":        "create_note",
			"description": "Create a markdown note inside the vault (auto-creating parent folders). Refuses to overwrite an existing note unless overwrite is true.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"path":      map[string]any{"type": "string", "description": "Vault-relative path (e.g. Projects/Spec.md)."},
					"content":   map[string]any{"type": "string", "description": "Markdown content to write."},
					"overwrite": map[string]any{"type": "boolean", "description": "Allow replacing an existing note (default false)."},
				},
				"required": []string{"path", "content"},
			},
		},
		{
			"name":        "append_note",
			"description": "Append markdown text to the end of an existing note, or under a specific # Heading section.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"path":    map[string]any{"type": "string", "description": "Vault-relative path (e.g. Projects/Plan.md)."},
					"content": map[string]any{"type": "string", "description": "Markdown content to append."},
					"heading": map[string]any{"type": "string", "description": "Optional heading (e.g. ## Decisions) to append under."},
				},
				"required": []string{"path", "content"},
			},
		},
		{
			"name":        "patch_note",
			"description": "Replace an exact substring inside an existing note.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"path":         map[string]any{"type": "string", "description": "Vault-relative path (e.g. Projects/Plan.md)."},
					"find_text":    map[string]any{"type": "string", "description": "Exact substring to find."},
					"replace_text": map[string]any{"type": "string", "description": "Replacement text."},
					"replace_all":  map[string]any{"type": "boolean", "description": "Replace every occurrence instead of only the first."},
				},
				"required": []string{"path", "find_text", "replace_text"},
			},
		},
		{
			"name":        "delete_note",
			"description": "Delete a note by moving it to the vault's .trash folder (default) or removing it permanently.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"path":      map[string]any{"type": "string", "description": "Vault-relative path (e.g. Projects/Plan.md)."},
					"permanent": map[string]any{"type": "boolean", "description": "Permanently remove instead of moving to .trash (default false)."},
				},
				"required": []string{"path"},
			},
		},
	}
}
