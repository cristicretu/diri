package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode"
)

// DiscoveredVault represents an entry from Obsidian's local obsidian.json config.
type DiscoveredVault struct {
	Name string `json:"name"`
	Path string `json:"path"`
	Open bool   `json:"open"`
}

func obsidianConfigPath() string {
	if env := strings.TrimSpace(os.Getenv("DIRI_OBSIDIAN_CONFIG")); env != "" {
		return env
	}
	home, _ := os.UserHomeDir()
	switch runtime.GOOS {
	case "darwin":
		if home == "" {
			return ""
		}
		return filepath.Join(home, "Library", "Application Support", "obsidian", "obsidian.json")
	case "windows":
		if appData := os.Getenv("APPDATA"); appData != "" {
			return filepath.Join(appData, "obsidian", "obsidian.json")
		}
		if home != "" {
			return filepath.Join(home, "AppData", "Roaming", "obsidian", "obsidian.json")
		}
		return ""
	default:
		if xdg := os.Getenv("XDG_CONFIG_HOME"); xdg != "" {
			return filepath.Join(xdg, "obsidian", "obsidian.json")
		}
		if home == "" {
			return ""
		}
		return filepath.Join(home, ".config", "obsidian", "obsidian.json")
	}
}

func DiscoverVaults() []DiscoveredVault {
	cfgPath := obsidianConfigPath()
	if cfgPath == "" {
		return []DiscoveredVault{}
	}
	data, err := os.ReadFile(cfgPath)
	if err != nil {
		return []DiscoveredVault{}
	}
	var parsed struct {
		Vaults map[string]struct {
			Path string `json:"path"`
			TS   int64  `json:"ts"`
			Open bool   `json:"open"`
		} `json:"vaults"`
	}
	if err := json.Unmarshal(data, &parsed); err != nil {
		return []DiscoveredVault{}
	}
	type item struct {
		v  DiscoveredVault
		ts int64
	}
	items := make([]item, 0, len(parsed.Vaults))
	seen := make(map[string]bool)
	for _, entry := range parsed.Vaults {
		p := strings.TrimSpace(entry.Path)
		if p == "" {
			continue
		}
		st, err := os.Stat(p)
		if err != nil || !st.IsDir() {
			continue
		}
		abs, err := filepath.Abs(p)
		if err == nil {
			p = abs
		}
		if seen[p] {
			continue
		}
		seen[p] = true
		items = append(items, item{
			v: DiscoveredVault{
				Name: filepath.Base(p),
				Path: p,
				Open: entry.Open,
			},
			ts: entry.TS,
		})
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].v.Open != items[j].v.Open {
			return items[i].v.Open
		}
		if items[i].ts != items[j].ts {
			return items[i].ts > items[j].ts
		}
		return strings.ToLower(items[i].v.Name) < strings.ToLower(items[j].v.Name)
	})
	out := make([]DiscoveredVault, 0, len(items))
	for _, it := range items {
		out = append(out, it.v)
	}
	return out
}

// Vault enforces strict path confinement and provides Obsidian-native operations.
type Vault struct {
	Root    string
	Name    string
	writeMu sync.Mutex
}

func OpenVault(vaultPath string) (*Vault, error) {
	p := strings.TrimSpace(vaultPath)
	if p == "" {
		return nil, errors.New("vault path is required")
	}
	if strings.HasPrefix(p, "~/") || p == "~" {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			if p == "~" {
				p = home
			} else {
				p = filepath.Join(home, p[2:])
			}
		}
	}
	abs, err := filepath.Abs(p)
	if err != nil {
		return nil, fmt.Errorf("invalid vault path: %w", err)
	}
	real, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return nil, fmt.Errorf("vault folder not found: %w", err)
	}
	st, err := os.Stat(real)
	if err != nil || !st.IsDir() {
		return nil, fmt.Errorf("vault path is not a directory: %s", real)
	}
	return &Vault{
		Root: real,
		Name: filepath.Base(real),
	}, nil
}

func isProtectedSegment(seg string) bool {
	return strings.EqualFold(seg, ".obsidian") || strings.EqualFold(seg, ".git")
}

func isIgnoredWalkDir(name string) bool {
	return strings.EqualFold(name, ".obsidian") || strings.EqualFold(name, ".git") || strings.EqualFold(name, ".trash")
}

func hasProtectedSegment(relSlash string) bool {
	for _, seg := range strings.Split(relSlash, "/") {
		if isProtectedSegment(seg) {
			return true
		}
	}
	return false
}

func isStrictlyInside(root, target string) (string, bool) {
	rel, err := filepath.Rel(root, target)
	if err != nil {
		return "", false
	}
	if rel == "." || rel == ".." || filepath.IsAbs(rel) {
		return "", false
	}
	sep := string(filepath.Separator)
	if strings.HasPrefix(rel, ".."+sep) {
		return "", false
	}
	return filepath.ToSlash(rel), true
}

func isInsideOrRoot(root, target string) bool {
	if target == root {
		return true
	}
	_, ok := isStrictlyInside(root, target)
	return ok
}

// ResolvePath resolves a vault-relative path, rejecting traversal, absolute escapes,
// symlink escapes (including via ancestor symlinks or dangling symlinks), and protected
// directories (.obsidian/, .git/) on writes.
func (v *Vault) ResolvePath(raw string, forWrite bool) (absPath string, relSlash string, err error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", "", errors.New("path is required")
	}
	if strings.ContainsRune(s, 0) {
		return "", "", errors.New("invalid path: contains null byte")
	}
	if filepath.IsAbs(s) || strings.HasPrefix(s, "/") || strings.HasPrefix(s, "\\") {
		return "", "", fmt.Errorf("path must be relative to the vault: %q", raw)
	}
	// Reject Windows drive-letter paths (e.g. C:\foo or C:foo) on all platforms.
	if len(s) >= 2 && s[1] == ':' && ((s[0] >= 'a' && s[0] <= 'z') || (s[0] >= 'A' && s[0] <= 'Z')) {
		return "", "", fmt.Errorf("path must be relative to the vault: %q", raw)
	}

	norm := strings.ReplaceAll(s, "\\", "/")
	for _, seg := range strings.Split(norm, "/") {
		if seg == ".." {
			return "", "", fmt.Errorf("path escapes vault: %q", raw)
		}
	}
	cleaned := path.Clean(norm)
	if cleaned == "." || cleaned == ".." || strings.HasPrefix(cleaned, "../") || strings.HasPrefix(cleaned, "/") {
		return "", "", fmt.Errorf("path escapes vault: %q", raw)
	}
	if forWrite && hasProtectedSegment(cleaned) {
		return "", "", fmt.Errorf("writing inside .obsidian/ or .git/ is not allowed: %q", cleaned)
	}

	segs := strings.Split(cleaned, "/")
	cur := v.Root
	for i, seg := range segs {
		cand := filepath.Join(cur, seg)
		fi, lerr := os.Lstat(cand)
		if lerr != nil {
			if os.IsNotExist(lerr) {
				// Remaining path components don't exist yet; join them cleanly onto cur.
				for _, rem := range segs[i:] {
					cur = filepath.Join(cur, rem)
				}
				break
			}
			return "", "", fmt.Errorf("cannot inspect path %q: %w", raw, lerr)
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			resolved, rerr := filepath.EvalSymlinks(cand)
			if rerr != nil {
				return "", "", fmt.Errorf("path traverses an unresolvable symlink: %q", raw)
			}
			if !isInsideOrRoot(v.Root, resolved) {
				return "", "", fmt.Errorf("symlink escapes vault: %q", raw)
			}
			if forWrite {
				if relStep, ok := isStrictlyInside(v.Root, resolved); ok && hasProtectedSegment(relStep) {
					return "", "", fmt.Errorf("symlink targets protected directory (.obsidian/ or .git/): %q", raw)
				}
			}
			cur = resolved
		} else {
			cur = cand
		}
	}

	rel, ok := isStrictlyInside(v.Root, cur)
	if !ok {
		return "", "", fmt.Errorf("path escapes vault: %q", raw)
	}
	if forWrite && hasProtectedSegment(rel) {
		return "", "", fmt.Errorf("writing inside .obsidian/ or .git/ is not allowed: %q", rel)
	}
	return cur, rel, nil
}

// ResolveFolder resolves an optional folder filter strictly inside the vault (empty means root).
func (v *Vault) ResolveFolder(folder string) (string, error) {
	f := strings.TrimSpace(folder)
	if f == "" || f == "." || f == "/" {
		return "", nil
	}
	_, rel, err := v.ResolvePath(f, false)
	if err != nil {
		return "", err
	}
	return rel, nil
}

// NoteMeta holds indexed metadata for a markdown note inside the vault.
type NoteMeta struct {
	Path        string   `json:"path"`
	Title       string   `json:"title"`
	Folder      string   `json:"folder"`
	MTimeUnix   int64    `json:"mtime"`
	Size        int64    `json:"size"`
	Tags        []string `json:"tags"`
	Aliases     []string `json:"aliases,omitempty"`
	Frontmatter map[string]any
	Links       []string
	Body        string
	Raw         string
}

func noteTitleFromPath(relSlash string) string {
	base := path.Base(relSlash)
	if strings.HasSuffix(strings.ToLower(base), ".md") {
		return base[:len(base)-3]
	}
	return base
}

func (v *Vault) WalkMarkdownFiles() ([]string, error) {
	var files []string
	err := filepath.WalkDir(v.Root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if p == v.Root {
			return nil
		}
		name := d.Name()
		if d.IsDir() {
			if isIgnoredWalkDir(name) {
				return filepath.SkipDir
			}
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			real, rerr := filepath.EvalSymlinks(p)
			if rerr != nil {
				return nil
			}
			if !isInsideOrRoot(v.Root, real) {
				return nil
			}
			st, serr := os.Stat(real)
			if serr != nil || st.IsDir() {
				return nil
			}
		}
		if !strings.HasSuffix(strings.ToLower(name), ".md") {
			return nil
		}
		rel, ok := isStrictlyInside(v.Root, p)
		if !ok {
			return nil
		}
		files = append(files, rel)
		return nil
	})
	if err != nil {
		return nil, err
	}
	sort.Strings(files)
	return files, nil
}

func (v *Vault) ReadNoteMeta(relSlash string) (*NoteMeta, error) {
	absPath, canonRel, err := v.ResolvePath(relSlash, false)
	if err != nil {
		return nil, err
	}
	st, err := os.Stat(absPath)
	if err != nil {
		return nil, err
	}
	if st.IsDir() {
		return nil, fmt.Errorf("path is a directory: %s", canonRel)
	}
	rawBytes, err := os.ReadFile(absPath)
	if err != nil {
		return nil, err
	}
	raw := string(rawBytes)
	fm, body := parseFrontmatter(raw)
	tags := extractAllTags(fm, body)
	links := extractWikilinks(body)
	aliases := extractStringList(fm, "aliases", "alias")
	folder := path.Dir(canonRel)
	if folder == "." {
		folder = ""
	}
	return &NoteMeta{
		Path:        canonRel,
		Title:       noteTitleFromPath(canonRel),
		Folder:      folder,
		MTimeUnix:   st.ModTime().Unix(),
		Size:        st.Size(),
		Tags:        tags,
		Aliases:     aliases,
		Frontmatter: fm,
		Links:       links,
		Body:        body,
		Raw:         raw,
	}, nil
}

// ResolveNoteForRead accepts an exact vault-relative path, path without .md, or an unambiguous note title.
func (v *Vault) ResolveNoteForRead(query string) (string, string, error) {
	q := strings.TrimSpace(query)
	if q == "" {
		return "", "", errors.New("path is required")
	}
	// Always validate confinement first so escape attempts fail with a clear confinement error.
	abs1, rel1, err := v.ResolvePath(q, false)
	if err != nil {
		return "", "", err
	}
	if st, serr := os.Stat(abs1); serr == nil && !st.IsDir() {
		return abs1, rel1, nil
	}
	if !strings.HasSuffix(strings.ToLower(q), ".md") {
		if abs2, rel2, err2 := v.ResolvePath(q+".md", false); err2 == nil {
			if st, serr := os.Stat(abs2); serr == nil && !st.IsDir() {
				return abs2, rel2, nil
			}
		}
	}
	// If no slash, allow unambiguous basename / title lookup across the vault.
	norm := strings.ReplaceAll(q, "\\", "/")
	if !strings.Contains(norm, "/") {
		want := strings.TrimSuffix(norm, ".md")
		want = strings.TrimSuffix(want, ".MD")
		files, werr := v.WalkMarkdownFiles()
		if werr != nil {
			return "", "", werr
		}
		var matches []string
		for _, f := range files {
			if strings.EqualFold(noteTitleFromPath(f), want) {
				matches = append(matches, f)
			}
		}
		if len(matches) == 1 {
			a, r, rerr := v.ResolvePath(matches[0], false)
			return a, r, rerr
		}
		if len(matches) > 1 {
			return "", "", fmt.Errorf("ambiguous note %q matches %d notes: %s; specify the full vault-relative path", q, len(matches), strings.Join(matches, ", "))
		}
	}
	return "", "", fmt.Errorf("note not found: %s", rel1)
}

// ResolveNoteForTool validates and canonicalizes a path for gated write/delete operations.
func (v *Vault) ResolveNoteForTool(tool, rawPath string) (absPath string, relSlash string, exists bool, err error) {
	q := strings.TrimSpace(rawPath)
	if q == "" {
		return "", "", false, errors.New("path is required")
	}
	if tool == "create_note" {
		target := q
		if !strings.HasSuffix(strings.ToLower(target), ".md") {
			target += ".md"
		}
		a, r, rerr := v.ResolvePath(target, true)
		if rerr != nil {
			return "", "", false, rerr
		}
		st, serr := os.Stat(a)
		if serr == nil {
			if st.IsDir() {
				return "", "", true, fmt.Errorf("path is a directory: %s", r)
			}
			return a, r, true, nil
		}
		return a, r, false, nil
	}

	// Existing-note mutations: append_note, patch_note, delete_note.
	a1, r1, err := v.ResolvePath(q, true)
	if err != nil {
		return "", "", false, err
	}
	if st, serr := os.Stat(a1); serr == nil {
		if st.IsDir() {
			return "", "", true, fmt.Errorf("path is a directory: %s", r1)
		}
		return a1, r1, true, nil
	}
	if !strings.HasSuffix(strings.ToLower(q), ".md") {
		a2, r2, err2 := v.ResolvePath(q+".md", true)
		if err2 != nil {
			return "", "", false, err2
		}
		if st, serr := os.Stat(a2); serr == nil {
			if st.IsDir() {
				return "", "", true, fmt.Errorf("path is a directory: %s", r2)
			}
			return a2, r2, true, nil
		}
	}
	// Mutating operations MUST strictly target the exact vault-relative path (only normalizing
	// a missing .md extension in that exact directory). Never fall back to title/stem search
	// across other subdirectories, so renaming or deleting a note between approval and execution
	// cannot silently mutate a different folder's note.
	return "", "", false, fmt.Errorf("note not found: %s", r1)
}

// ── Markdown, YAML Frontmatter, Tags & Wikilinks ─────────────────────────────

func parseFrontmatter(raw string) (map[string]any, string) {
	norm := strings.ReplaceAll(raw, "\r\n", "\n")
	if !strings.HasPrefix(norm, "---\n") && norm != "---" {
		return map[string]any{}, raw
	}
	rest := norm[4:]
	lines := strings.Split(rest, "\n")
	endIdx := -1
	for i, line := range lines {
		trim := strings.TrimSpace(line)
		if trim == "---" || trim == "..." {
			endIdx = i
			break
		}
	}
	if endIdx < 0 {
		return map[string]any{}, raw
	}
	fmLines := lines[:endIdx]
	body := strings.Join(lines[endIdx+1:], "\n")
	fm := make(map[string]any)
	curKey := ""
	var curList []string
	flushList := func() {
		if curKey != "" && curList != nil {
			fm[curKey] = curList
		}
		curKey = ""
		curList = nil
	}
	for _, line := range fmLines {
		trim := strings.TrimSpace(line)
		if trim == "" || strings.HasPrefix(trim, "#") {
			continue
		}
		if strings.HasPrefix(trim, "- ") && curKey != "" {
			item := unquoteYAML(strings.TrimSpace(trim[2:]))
			if item != "" {
				curList = append(curList, item)
			}
			continue
		}
		flushList()
		colon := strings.IndexByte(line, ':')
		if colon <= 0 {
			continue
		}
		key := strings.TrimSpace(line[:colon])
		val := strings.TrimSpace(line[colon+1:])
		if val == "" {
			curKey = key
			curList = []string{}
			continue
		}
		if strings.HasPrefix(val, "[") && strings.HasSuffix(val, "]") {
			inner := strings.TrimSpace(val[1 : len(val)-1])
			var arr []string
			if inner != "" {
				for _, part := range strings.Split(inner, ",") {
					it := unquoteYAML(strings.TrimSpace(part))
					if it != "" {
						arr = append(arr, it)
					}
				}
			}
			fm[key] = arr
			continue
		}
		fm[key] = parseYAMLScalar(val)
	}
	flushList()
	return fm, body
}

func unquoteYAML(s string) string {
	if len(s) >= 2 {
		if (s[0] == '"' && s[len(s)-1] == '"') || (s[0] == '\'' && s[len(s)-1] == '\'') {
			return s[1 : len(s)-1]
		}
	}
	return s
}

func parseYAMLScalar(s string) any {
	if strings.EqualFold(s, "true") {
		return true
	}
	if strings.EqualFold(s, "false") {
		return false
	}
	return unquoteYAML(s)
}

func extractStringList(fm map[string]any, keys ...string) []string {
	var out []string
	seen := make(map[string]bool)
	add := func(s string) {
		s = strings.TrimSpace(s)
		if s == "" || seen[s] {
			return
		}
		seen[s] = true
		out = append(out, s)
	}
	for _, k := range keys {
		v, ok := fm[k]
		if !ok || v == nil {
			continue
		}
		switch val := v.(type) {
		case []string:
			for _, item := range val {
				add(item)
			}
		case string:
			// Frontmatter `tags: foo, bar` or `tags: foo bar`
			if strings.Contains(val, ",") {
				for _, p := range strings.Split(val, ",") {
					add(p)
				}
			} else if strings.ContainsAny(val, " \t") && (k == "tags" || k == "tag") {
				for _, p := range strings.Fields(val) {
					add(p)
				}
			} else {
				add(val)
			}
		}
	}
	return out
}

func normalizeTag(t string) string {
	t = strings.TrimSpace(t)
	t = strings.TrimPrefix(t, "#")
	return t
}

func stripCodeBlocksAndInlineCode(body string) string {
	lines := strings.Split(strings.ReplaceAll(body, "\r\n", "\n"), "\n")
	var kept []string
	inFence := false
	fenceChar := byte(0)
	for _, line := range lines {
		trim := strings.TrimSpace(line)
		if strings.HasPrefix(trim, "```") || strings.HasPrefix(trim, "~~~") {
			ch := trim[0]
			if !inFence {
				inFence = true
				fenceChar = ch
			} else if ch == fenceChar {
				inFence = false
				fenceChar = 0
			}
			continue
		}
		if inFence {
			continue
		}
		// Strip inline `code` spans on this line.
		var sb strings.Builder
		inTick := false
		for i := 0; i < len(line); i++ {
			if line[i] == '`' {
				inTick = !inTick
				sb.WriteByte(' ')
				continue
			}
			if !inTick {
				sb.WriteByte(line[i])
			}
		}
		kept = append(kept, sb.String())
	}
	return strings.Join(kept, "\n")
}

func extractAllTags(fm map[string]any, body string) []string {
	seen := make(map[string]bool)
	var out []string
	add := func(raw string) {
		t := normalizeTag(raw)
		if t == "" {
			return
		}
		low := strings.ToLower(t)
		if seen[low] {
			return
		}
		seen[low] = true
		out = append(out, t)
	}
	for _, t := range extractStringList(fm, "tags", "tag") {
		add(t)
	}
	clean := stripCodeBlocksAndInlineCode(body)
	runes := []rune(clean)
	for i := 0; i < len(runes); i++ {
		if runes[i] != '#' {
			continue
		}
		if i > 0 && !unicode.IsSpace(runes[i-1]) && runes[i-1] != '(' && runes[i-1] != '[' && runes[i-1] != ',' {
			continue
		}
		j := i + 1
		hasLetter := false
		for j < len(runes) {
			r := runes[j]
			if unicode.IsLetter(r) || r == '_' {
				hasLetter = true
				j++
				continue
			}
			if unicode.IsDigit(r) || r == '-' || r == '/' {
				j++
				continue
			}
			break
		}
		if j > i+1 && hasLetter {
			tag := strings.TrimRight(string(runes[i+1:j]), "/-")
			if tag != "" {
				add(tag)
			}
		}
		i = j - 1
	}
	sort.Strings(out)
	return out
}

func extractWikilinks(body string) []string {
	clean := stripCodeBlocksAndInlineCode(body)
	seen := make(map[string]bool)
	var out []string
	for i := 0; i+3 < len(clean); i++ {
		if clean[i] == '[' && clean[i+1] == '[' {
			end := strings.Index(clean[i+2:], "]]")
			if end < 0 {
				break
			}
			inner := clean[i+2 : i+2+end]
			i = i + 2 + end + 1
			if strings.Contains(inner, "\n") {
				continue
			}
			// Strip |alias and #heading
			if pipe := strings.IndexByte(inner, '|'); pipe >= 0 {
				inner = inner[:pipe]
			}
			if hash := strings.IndexByte(inner, '#'); hash >= 0 {
				inner = inner[:hash]
			}
			target := strings.TrimSpace(inner)
			target = strings.TrimSuffix(target, ".md")
			target = strings.TrimSuffix(target, ".MD")
			if target == "" {
				continue
			}
			low := strings.ToLower(target)
			if !seen[low] {
				seen[low] = true
				out = append(out, target)
			}
		}
	}
	return out
}

func wikilinkMatchesNote(linkTarget, noteRelPath, noteTitle string) bool {
	lt := strings.TrimSuffix(strings.TrimSuffix(strings.TrimSpace(strings.ReplaceAll(linkTarget, "\\", "/")), ".md"), ".MD")
	relNoExt := strings.TrimSuffix(strings.TrimSuffix(noteRelPath, ".md"), ".MD")
	if strings.EqualFold(lt, relNoExt) {
		return true
	}
	if !strings.Contains(lt, "/") && strings.EqualFold(lt, noteTitle) {
		return true
	}
	// Suffix path match e.g. [[sub/Note]] matching dir/sub/Note
	if strings.Contains(lt, "/") && strings.HasSuffix(strings.ToLower(relNoExt), "/"+strings.ToLower(lt)) {
		return true
	}
	return false
}

func stripWikilinksFromLine(line string) string {
	var sb strings.Builder
	for i := 0; i < len(line); {
		if i+1 < len(line) && line[i] == '[' && line[i+1] == '[' {
			if end := strings.Index(line[i+2:], "]]"); end >= 0 {
				sb.WriteByte(' ')
				i = i + 2 + end + 2
				continue
			}
		}
		sb.WriteByte(line[i])
		i++
	}
	return sb.String()
}

func containsWholeWordFold(haystack, needle string) bool {
	if needle == "" {
		return false
	}
	hl := strings.ToLower(haystack)
	nl := strings.ToLower(needle)
	start := 0
	for {
		idx := strings.Index(hl[start:], nl)
		if idx < 0 {
			return false
		}
		pos := start + idx
		end := pos + len(nl)
		leftOK := pos == 0 || !isWordChar(rune(hl[pos-1]))
		rightOK := end == len(hl) || !isWordChar(rune(hl[end]))
		if leftOK && rightOK {
			return true
		}
		start = pos + 1
	}
}

func isWordChar(r rune) bool {
	return unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_'
}

// ── Obsidian Operations ──────────────────────────────────────────────────────

type TagCount struct {
	Tag   string `json:"tag"`
	Count int    `json:"count"`
}

func (v *Vault) VaultInfo() (map[string]any, error) {
	files, err := v.WalkMarkdownFiles()
	if err != nil {
		return nil, err
	}
	folders := make(map[string]bool)
	tagCounts := make(map[string]int)
	tagCase := make(map[string]string)
	for _, f := range files {
		dir := path.Dir(f)
		for dir != "." && dir != "" {
			folders[dir] = true
			dir = path.Dir(dir)
		}
		nm, err := v.ReadNoteMeta(f)
		if err != nil {
			continue
		}
		for _, t := range nm.Tags {
			low := strings.ToLower(t)
			tagCounts[low]++
			if _, ok := tagCase[low]; !ok {
				tagCase[low] = t
			}
		}
	}
	topTags := sortTagCounts(tagCounts, tagCase, 20)
	return map[string]any{
		"name":         v.Name,
		"path":         v.Root,
		"note_count":   len(files),
		"folder_count": len(folders),
		"top_tags":     topTags,
	}, nil
}

func sortTagCounts(counts map[string]int, canonical map[string]string, limit int) []TagCount {
	out := make([]TagCount, 0, len(counts))
	for low, c := range counts {
		out = append(out, TagCount{Tag: canonical[low], Count: c})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Count != out[j].Count {
			return out[i].Count > out[j].Count
		}
		return strings.ToLower(out[i].Tag) < strings.ToLower(out[j].Tag)
	})
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out
}

func (v *Vault) ListTags(limit int) ([]TagCount, error) {
	if limit <= 0 {
		limit = 100
	}
	files, err := v.WalkMarkdownFiles()
	if err != nil {
		return nil, err
	}
	counts := make(map[string]int)
	canon := make(map[string]string)
	for _, f := range files {
		nm, err := v.ReadNoteMeta(f)
		if err != nil {
			continue
		}
		for _, t := range nm.Tags {
			low := strings.ToLower(t)
			counts[low]++
			if _, ok := canon[low]; !ok {
				canon[low] = t
			}
		}
	}
	return sortTagCounts(counts, canon, limit), nil
}

func noteHasTag(tags []string, want string) bool {
	w := strings.ToLower(normalizeTag(want))
	if w == "" {
		return true
	}
	for _, t := range tags {
		tl := strings.ToLower(t)
		if tl == w || strings.HasPrefix(tl, w+"/") {
			return true
		}
	}
	return false
}

func noteInFolder(relPath, folder string) bool {
	if folder == "" {
		return true
	}
	fl := strings.ToLower(strings.TrimSuffix(folder, "/"))
	pl := strings.ToLower(relPath)
	return strings.HasPrefix(pl, fl+"/")
}

func (v *Vault) ListNotes(folder, tag, query, sortBy string, limit, offset int) ([]map[string]any, int, error) {
	folderRel, err := v.ResolveFolder(folder)
	if err != nil {
		return nil, 0, err
	}
	files, err := v.WalkMarkdownFiles()
	if err != nil {
		return nil, 0, err
	}
	ql := strings.ToLower(strings.TrimSpace(query))
	var matched []*NoteMeta
	for _, f := range files {
		if !noteInFolder(f, folderRel) {
			continue
		}
		nm, err := v.ReadNoteMeta(f)
		if err != nil {
			continue
		}
		if tag != "" && !noteHasTag(nm.Tags, tag) {
			continue
		}
		if ql != "" && !strings.Contains(strings.ToLower(nm.Path), ql) && !strings.Contains(strings.ToLower(nm.Title), ql) {
			continue
		}
		matched = append(matched, nm)
	}
	switch strings.ToLower(strings.TrimSpace(sortBy)) {
	case "name", "title", "path":
		sort.Slice(matched, func(i, j int) bool {
			return strings.ToLower(matched[i].Path) < strings.ToLower(matched[j].Path)
		})
	case "size":
		sort.Slice(matched, func(i, j int) bool {
			if matched[i].Size != matched[j].Size {
				return matched[i].Size > matched[j].Size
			}
			return matched[i].Path < matched[j].Path
		})
	default: // mtime descending
		sort.Slice(matched, func(i, j int) bool {
			if matched[i].MTimeUnix != matched[j].MTimeUnix {
				return matched[i].MTimeUnix > matched[j].MTimeUnix
			}
			return matched[i].Path < matched[j].Path
		})
	}
	total := len(matched)
	if offset < 0 {
		offset = 0
	}
	if limit <= 0 {
		limit = 50
	}
	if limit > 500 {
		limit = 500
	}
	if offset > total {
		offset = total
	}
	end := offset + limit
	if end > total {
		end = total
	}
	out := make([]map[string]any, 0, end-offset)
	for _, nm := range matched[offset:end] {
		tags := nm.Tags
		if tags == nil {
			tags = []string{}
		}
		out = append(out, map[string]any{
			"path":  nm.Path,
			"title": nm.Title,
			"mtime": nm.MTimeUnix,
			"size":  nm.Size,
			"tags":  tags,
		})
	}
	return out, total, nil
}

type BacklinkItem struct {
	Path    string `json:"path"`
	Title   string `json:"title"`
	Snippet string `json:"snippet"`
}

func (v *Vault) GetBacklinks(noteQuery string) (targetPath string, linked []BacklinkItem, unlinked []BacklinkItem, err error) {
	_, canonRel, err := v.ResolveNoteForRead(noteQuery)
	if err != nil {
		return "", nil, nil, err
	}
	targetMeta, err := v.ReadNoteMeta(canonRel)
	if err != nil {
		return "", nil, nil, err
	}
	files, err := v.WalkMarkdownFiles()
	if err != nil {
		return "", nil, nil, err
	}
	mentionTerms := append([]string{targetMeta.Title}, targetMeta.Aliases...)
	linked = []BacklinkItem{}
	unlinked = []BacklinkItem{}

	for _, f := range files {
		if strings.EqualFold(f, canonRel) {
			continue
		}
		nm, err := v.ReadNoteMeta(f)
		if err != nil {
			continue
		}
		isLinked := false
		for _, lk := range nm.Links {
			if wikilinkMatchesNote(lk, canonRel, targetMeta.Title) {
				isLinked = true
				break
			}
		}
		lines := strings.Split(strings.ReplaceAll(nm.Body, "\r\n", "\n"), "\n")
		if isLinked {
			snip := ""
			for _, ln := range lines {
				if strings.Contains(ln, "[[") {
					for _, lk := range extractWikilinks(ln) {
						if wikilinkMatchesNote(lk, canonRel, targetMeta.Title) {
							snip = strings.TrimSpace(ln)
							break
						}
					}
				}
				if snip != "" {
					break
				}
			}
			linked = append(linked, BacklinkItem{Path: nm.Path, Title: nm.Title, Snippet: truncateStr(snip, 200)})
		} else {
			for _, ln := range lines {
				cleaned := stripWikilinksFromLine(ln)
				matched := false
				for _, term := range mentionTerms {
					if len(term) >= 2 && containsWholeWordFold(cleaned, term) {
						matched = true
						break
					}
				}
				if matched {
					unlinked = append(unlinked, BacklinkItem{Path: nm.Path, Title: nm.Title, Snippet: truncateStr(strings.TrimSpace(ln), 200)})
					break
				}
			}
		}
	}
	return canonRel, linked, unlinked, nil
}

func (v *Vault) ReadNote(noteQuery string) (map[string]any, error) {
	_, canonRel, err := v.ResolveNoteForRead(noteQuery)
	if err != nil {
		return nil, err
	}
	nm, err := v.ReadNoteMeta(canonRel)
	if err != nil {
		return nil, err
	}
	_, linked, _, _ := v.GetBacklinks(canonRel)
	backlinkPaths := make([]string, 0, len(linked))
	for _, b := range linked {
		backlinkPaths = append(backlinkPaths, b.Path)
	}
	tags := nm.Tags
	if tags == nil {
		tags = []string{}
	}
	links := nm.Links
	if links == nil {
		links = []string{}
	}
	return map[string]any{
		"path":        nm.Path,
		"title":       nm.Title,
		"mtime":       nm.MTimeUnix,
		"size":        nm.Size,
		"content":     nm.Raw,
		"frontmatter": nm.Frontmatter,
		"tags":        tags,
		"wikilinks":   links,
		"backlinks":   backlinkPaths,
	}, nil
}

func (v *Vault) SearchNotes(query, folder, tag string, limit int) ([]map[string]any, error) {
	q := strings.TrimSpace(query)
	if q == "" {
		return nil, errors.New("query is required")
	}
	folderRel, err := v.ResolveFolder(folder)
	if err != nil {
		return nil, err
	}
	if limit <= 0 {
		limit = 30
	}
	if limit > 200 {
		limit = 200
	}
	files, err := v.WalkMarkdownFiles()
	if err != nil {
		return nil, err
	}
	ql := strings.ToLower(q)
	type hit struct {
		score    int
		mtime    int64
		nm       *NoteMeta
		snippets []string
	}
	var hits []hit
	for _, f := range files {
		if !noteInFolder(f, folderRel) {
			continue
		}
		nm, err := v.ReadNoteMeta(f)
		if err != nil {
			continue
		}
		if tag != "" && !noteHasTag(nm.Tags, tag) {
			continue
		}
		score := 0
		if strings.Contains(strings.ToLower(nm.Title), ql) {
			score += 10
		}
		if strings.Contains(strings.ToLower(nm.Path), ql) {
			score += 4
		}
		for _, t := range nm.Tags {
			if strings.Contains(strings.ToLower(t), ql) {
				score += 5
				break
			}
		}
		var snips []string
		lines := strings.Split(strings.ReplaceAll(nm.Raw, "\r\n", "\n"), "\n")
		for idx, ln := range lines {
			if strings.Contains(strings.ToLower(ln), ql) {
				score += 2
				if len(snips) < 3 {
					snips = append(snips, fmt.Sprintf("L%d: %s", idx+1, truncateStr(strings.TrimSpace(ln), 180)))
				}
			}
		}
		if score == 0 {
			continue
		}
		hits = append(hits, hit{score: score, mtime: nm.MTimeUnix, nm: nm, snippets: snips})
	}
	sort.Slice(hits, func(i, j int) bool {
		if hits[i].score != hits[j].score {
			return hits[i].score > hits[j].score
		}
		return hits[i].mtime > hits[j].mtime
	})
	if len(hits) > limit {
		hits = hits[:limit]
	}
	out := make([]map[string]any, 0, len(hits))
	for _, h := range hits {
		tags := h.nm.Tags
		if tags == nil {
			tags = []string{}
		}
		snips := h.snippets
		if snips == nil {
			snips = []string{}
		}
		out = append(out, map[string]any{
			"path":     h.nm.Path,
			"title":    h.nm.Title,
			"mtime":    h.nm.MTimeUnix,
			"tags":     tags,
			"snippets": snips,
		})
	}
	return out, nil
}

// formatMomentDate converts Obsidian's Moment.js daily note format tokens into a Go-formatted date string.
func formatMomentDate(t time.Time, format string) string {
	if strings.TrimSpace(format) == "" {
		format = "YYYY-MM-DD"
	}
	repl := []struct{ tok, val string }{
		{"YYYY", t.Format("2006")},
		{"YY", t.Format("06")},
		{"MMMM", t.Format("January")},
		{"MMM", t.Format("Jan")},
		{"MM", t.Format("01")},
		{"DD", t.Format("02")},
		{"dddd", t.Format("Monday")},
		{"ddd", t.Format("Mon")},
		{"M", t.Format("1")},
		{"D", t.Format("2")},
	}
	var sb strings.Builder
	for i := 0; i < len(format); {
		if format[i] == '[' {
			if end := strings.IndexByte(format[i+1:], ']'); end >= 0 {
				sb.WriteString(format[i+1 : i+1+end])
				i = i + 1 + end + 1
				continue
			}
		}
		matched := false
		for _, r := range repl {
			if strings.HasPrefix(format[i:], r.tok) {
				sb.WriteString(r.val)
				i += len(r.tok)
				matched = true
				break
			}
		}
		if !matched {
			sb.WriteByte(format[i])
			i++
		}
	}
	return sb.String()
}

func (v *Vault) GetDailyNote(dateStr string) (map[string]any, error) {
	var dt time.Time
	if strings.TrimSpace(dateStr) == "" {
		dt = time.Now()
	} else {
		parsed, err := time.Parse("2006-01-02", strings.TrimSpace(dateStr))
		if err != nil {
			return nil, fmt.Errorf("invalid date %q (expected YYYY-MM-DD)", dateStr)
		}
		dt = parsed
	}
	folder := ""
	format := "YYYY-MM-DD"
	cfgPath := filepath.Join(v.Root, ".obsidian", "daily-notes.json")
	if b, err := os.ReadFile(cfgPath); err == nil {
		var cfg struct {
			Folder string `json:"folder"`
			Format string `json:"format"`
		}
		if json.Unmarshal(b, &cfg) == nil {
			folder = strings.TrimSpace(cfg.Folder)
			if strings.TrimSpace(cfg.Format) != "" {
				format = strings.TrimSpace(cfg.Format)
			}
		}
	}
	name := formatMomentDate(dt, format)
	if !strings.HasSuffix(strings.ToLower(name), ".md") {
		name += ".md"
	}
	rel := name
	if folder != "" {
		rel = path.Join(strings.ReplaceAll(folder, "\\", "/"), name)
	}
	abs, canonRel, err := v.ResolvePath(rel, false)
	if err != nil {
		return nil, err
	}
	if _, err := os.Stat(abs); err != nil {
		return nil, fmt.Errorf("daily note not found at %s", canonRel)
	}
	res, err := v.ReadNote(canonRel)
	if err != nil {
		return nil, err
	}
	res["date"] = dt.Format("2006-01-02")
	return res, nil
}

// ── Write / Delete Operations (strictly confined) ────────────────────────────

func atomicWriteFile(absPath string, data []byte, defaultMode os.FileMode) error {
	mode := defaultMode
	if st, err := os.Stat(absPath); err == nil {
		mode = st.Mode().Perm()
	}
	dir := filepath.Dir(absPath)
	tmp, err := os.CreateTemp(dir, ".diri-obsidian-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tmpPath, mode); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, absPath); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func (v *Vault) CreateNote(rawPath, content string, overwrite bool) (map[string]any, error) {
	v.writeMu.Lock()
	defer v.writeMu.Unlock()

	absPath, relSlash, exists, err := v.ResolveNoteForTool("create_note", rawPath)
	if err != nil {
		return nil, err
	}
	if exists && !overwrite {
		return nil, fmt.Errorf("note already exists: %s (pass overwrite: true to replace it)", relSlash)
	}
	dir := filepath.Dir(absPath)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, fmt.Errorf("create parent folder: %w", err)
	}
	// Re-verify confinement after MkdirAll.
	absCheck, relCheck, err := v.ResolvePath(relSlash, true)
	if err != nil {
		return nil, err
	}
	if err := atomicWriteFile(absCheck, []byte(content), 0o644); err != nil {
		return nil, fmt.Errorf("write note: %w", err)
	}
	return map[string]any{
		"path":        relCheck,
		"bytes":       len(content),
		"overwritten": exists,
	}, nil
}

func (v *Vault) AppendNote(rawPath, content, heading string) (map[string]any, error) {
	v.writeMu.Lock()
	defer v.writeMu.Unlock()

	absPath, relSlash, exists, err := v.ResolveNoteForTool("append_note", rawPath)
	if err != nil {
		return nil, err
	}
	if !exists {
		return nil, fmt.Errorf("note not found: %s", relSlash)
	}
	rawBytes, err := os.ReadFile(absPath)
	if err != nil {
		return nil, err
	}
	orig := string(rawBytes)
	var updated string
	h := strings.TrimSpace(heading)
	if h == "" {
		if orig == "" {
			updated = content
		} else if strings.HasSuffix(orig, "\n") {
			updated = orig + content
		} else {
			updated = orig + "\n" + content
		}
	} else {
		var ok bool
		updated, ok = appendUnderHeading(orig, h, content)
		if !ok {
			return nil, fmt.Errorf("heading %q not found in %s", h, relSlash)
		}
	}
	if err := atomicWriteFile(absPath, []byte(updated), 0o644); err != nil {
		return nil, fmt.Errorf("write note: %w", err)
	}
	return map[string]any{
		"path":    relSlash,
		"heading": h,
		"bytes":   len(updated),
	}, nil
}

func headingInfo(line string) (level int, text string) {
	trim := strings.TrimLeft(line, " \t")
	for level < len(trim) && trim[level] == '#' {
		level++
	}
	if level == 0 || level > 6 {
		return 0, ""
	}
	if level < len(trim) && trim[level] != ' ' && trim[level] != '\t' {
		return 0, ""
	}
	return level, strings.TrimSpace(trim[level:])
}

func appendUnderHeading(orig, targetHeading, addition string) (string, bool) {
	wantLevel, wantText := headingInfo(targetHeading)
	if wantText == "" {
		wantText = strings.TrimSpace(strings.TrimLeft(targetHeading, "#"))
	}
	lines := strings.Split(strings.ReplaceAll(orig, "\r\n", "\n"), "\n")
	matchIdx := -1
	matchLevel := 0
	for i, ln := range lines {
		lvl, txt := headingInfo(ln)
		if lvl == 0 {
			continue
		}
		if strings.EqualFold(txt, wantText) && (wantLevel == 0 || lvl == wantLevel) {
			matchIdx = i
			matchLevel = lvl
			break
		}
	}
	if matchIdx < 0 {
		return "", false
	}
	insertAt := len(lines)
	for i := matchIdx + 1; i < len(lines); i++ {
		lvl, _ := headingInfo(lines[i])
		if lvl > 0 && lvl <= matchLevel {
			insertAt = i
			break
		}
	}
	// Back up over trailing blank lines before the next heading so appended content sits inside the section.
	pos := insertAt
	for pos > matchIdx+1 && strings.TrimSpace(lines[pos-1]) == "" {
		pos--
	}
	addLines := strings.Split(strings.TrimRight(strings.ReplaceAll(addition, "\r\n", "\n"), "\n"), "\n")
	res := make([]string, 0, len(lines)+len(addLines))
	res = append(res, lines[:pos]...)
	res = append(res, addLines...)
	res = append(res, lines[pos:]...)
	return strings.Join(res, "\n"), true
}

func (v *Vault) PatchNote(rawPath, findText, replaceText string, replaceAll bool) (map[string]any, error) {
	if findText == "" {
		return nil, errors.New("find_text is required")
	}
	v.writeMu.Lock()
	defer v.writeMu.Unlock()

	absPath, relSlash, exists, err := v.ResolveNoteForTool("patch_note", rawPath)
	if err != nil {
		return nil, err
	}
	if !exists {
		return nil, fmt.Errorf("note not found: %s", relSlash)
	}
	rawBytes, err := os.ReadFile(absPath)
	if err != nil {
		return nil, err
	}
	orig := string(rawBytes)
	count := strings.Count(orig, findText)
	if count == 0 {
		return nil, fmt.Errorf("find_text not found in %s", relSlash)
	}
	var updated string
	replaced := 1
	if replaceAll {
		updated = strings.ReplaceAll(orig, findText, replaceText)
		replaced = count
	} else {
		updated = strings.Replace(orig, findText, replaceText, 1)
	}
	if err := atomicWriteFile(absPath, []byte(updated), 0o644); err != nil {
		return nil, fmt.Errorf("write note: %w", err)
	}
	return map[string]any{
		"path":              relSlash,
		"replacements":      replaced,
		"remaining_matches": count - replaced,
	}, nil
}

func (v *Vault) prepareConfinedTrashDir(relSlash string) (string, error) {
	segs := []string{".trash"}
	if relDir := path.Dir(relSlash); relDir != "." && relDir != "" {
		segs = append(segs, strings.Split(relDir, "/")...)
	}
	cur := v.Root
	realTrashRoot := ""
	for i, seg := range segs {
		cand := filepath.Join(cur, seg)
		fi, lerr := os.Lstat(cand)
		if lerr != nil {
			if os.IsNotExist(lerr) {
				if merr := os.Mkdir(cand, 0o755); merr != nil {
					return "", fmt.Errorf("create .trash folder: %w", merr)
				}
				fi, lerr = os.Lstat(cand)
				if lerr != nil {
					return "", fmt.Errorf("inspect .trash folder: %w", lerr)
				}
			} else {
				return "", fmt.Errorf("inspect .trash folder: %w", lerr)
			}
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			return "", fmt.Errorf(".trash path cannot be a symlink: %s", seg)
		}
		if !fi.IsDir() {
			return "", fmt.Errorf(".trash path component is not a directory: %s", seg)
		}
		realDir, rerr := filepath.EvalSymlinks(cand)
		if rerr != nil {
			return "", fmt.Errorf("cannot canonicalize .trash path: %w", rerr)
		}
		if _, ok := isStrictlyInside(v.Root, realDir); !ok {
			return "", errors.New(".trash destination escapes vault")
		}
		if i == 0 {
			realTrashRoot = realDir
		} else if _, ok := isStrictlyInside(realTrashRoot, realDir); !ok {
			return "", errors.New(".trash destination escapes .trash directory")
		}
		cur = realDir
	}
	return cur, nil
}

func (v *Vault) DeleteNote(rawPath string, permanent bool) (map[string]any, error) {
	v.writeMu.Lock()
	defer v.writeMu.Unlock()

	absPath, relSlash, exists, err := v.ResolveNoteForTool("delete_note", rawPath)
	if err != nil {
		return nil, err
	}
	if !exists {
		return nil, fmt.Errorf("note not found: %s", relSlash)
	}
	if permanent {
		if err := os.Remove(absPath); err != nil {
			return nil, fmt.Errorf("delete note: %w", err)
		}
		return map[string]any{
			"path":      relSlash,
			"permanent": true,
		}, nil
	}
	trashDir, err := v.prepareConfinedTrashDir(relSlash)
	if err != nil {
		return nil, err
	}
	baseName := path.Base(relSlash)
	dst := filepath.Join(trashDir, baseName)
	if fi, lerr := os.Lstat(dst); lerr == nil {
		if fi.Mode()&os.ModeSymlink != 0 {
			return nil, fmt.Errorf(".trash destination is a symlink: %s", baseName)
		}
		ext := filepath.Ext(dst)
		stem := strings.TrimSuffix(dst, ext)
		for i := 1; ; i++ {
			cand := fmt.Sprintf("%s-%d%s", stem, i, ext)
			cfi, cerr := os.Lstat(cand)
			if os.IsNotExist(cerr) {
				dst = cand
				break
			}
			if cerr != nil {
				return nil, fmt.Errorf("inspect .trash destination: %w", cerr)
			}
			if cfi.Mode()&os.ModeSymlink != 0 {
				return nil, fmt.Errorf(".trash destination is a symlink: %s", filepath.Base(cand))
			}
		}
	} else if !os.IsNotExist(lerr) {
		return nil, fmt.Errorf("inspect .trash destination: %w", lerr)
	}
	trashRel, ok := isStrictlyInside(v.Root, dst)
	if !ok || !strings.HasPrefix(strings.ToLower(trashRel), ".trash/") {
		return nil, errors.New(".trash destination escapes vault")
	}
	if err := os.Rename(absPath, dst); err != nil {
		return nil, fmt.Errorf("move note to .trash: %w", err)
	}
	return map[string]any{
		"path":       relSlash,
		"permanent":  false,
		"trash_path": trashRel,
	}, nil
}

func truncateStr(s string, maxLen int) string {
	if len(s) <= maxLen {
		return s
	}
	return s[:maxLen] + "…"
}

func extractSnippet(body string, maxLen int) string {
	lines := strings.Split(strings.ReplaceAll(body, "\r\n", "\n"), "\n")
	var parts []string
	total := 0
	for _, ln := range lines {
		t := strings.TrimSpace(ln)
		if t == "" {
			continue
		}
		parts = append(parts, t)
		total += len(t) + 1
		if total >= maxLen {
			break
		}
	}
	return truncateStr(strings.Join(parts, " "), maxLen)
}
