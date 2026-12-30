package main

import (
	"context"
	"os"
	"path/filepath"
	"sort"
	"time"
)

// ObsidianEvent is emitted via `notifications/diri/obsidian_event` when `--emit-events` is set.
type ObsidianEvent struct {
	EventType   string   `json:"event_type"` // note.created | note.modified | note.deleted
	Path        string   `json:"path"`
	Title       string   `json:"title"`
	Vault       string   `json:"vault"`
	Tags        []string `json:"tags"`
	Snippet     string   `json:"snippet"`
	TimestampMS int64    `json:"timestamp_ms"`
}

type fileSnap struct {
	modNano int64
	size    int64
}

func snapshotVault(v *Vault) map[string]fileSnap {
	files, err := v.WalkMarkdownFiles()
	if err != nil {
		return map[string]fileSnap{}
	}
	snap := make(map[string]fileSnap, len(files))
	for _, rel := range files {
		st, err := os.Stat(filepath.Join(v.Root, filepath.FromSlash(rel)))
		if err != nil || st.IsDir() {
			continue
		}
		snap[rel] = fileSnap{
			modNano: st.ModTime().UnixNano(),
			size:    st.Size(),
		}
	}
	return snap
}

func diffSnapshots(v *Vault, prev, cur map[string]fileSnap, nowMS int64) []ObsidianEvent {
	var events []ObsidianEvent
	var created, modified, deleted []string

	for p, cs := range cur {
		ps, ok := prev[p]
		if !ok {
			created = append(created, p)
		} else if ps.modNano != cs.modNano || ps.size != cs.size {
			modified = append(modified, p)
		}
	}
	for p := range prev {
		if _, ok := cur[p]; !ok {
			deleted = append(deleted, p)
		}
	}
	sort.Strings(created)
	sort.Strings(modified)
	sort.Strings(deleted)

	build := func(evType, rel string) ObsidianEvent {
		ev := ObsidianEvent{
			EventType:   evType,
			Path:        rel,
			Title:       noteTitleFromPath(rel),
			Vault:       v.Name,
			Tags:        []string{},
			Snippet:     "",
			TimestampMS: nowMS,
		}
		if evType != "note.deleted" {
			if nm, err := v.ReadNoteMeta(rel); err == nil {
				if nm.Tags != nil {
					ev.Tags = nm.Tags
				}
				ev.Snippet = extractSnippet(nm.Body, 220)
			}
		}
		return ev
	}

	for _, p := range created {
		events = append(events, build("note.created", p))
	}
	for _, p := range modified {
		events = append(events, build("note.modified", p))
	}
	for _, p := range deleted {
		events = append(events, build("note.deleted", p))
	}
	return events
}

// StartWatcher polls the vault's markdown files on interval and calls emit for every
// note.created, note.modified, and note.deleted change after the initial baseline snapshot.
func StartWatcher(ctx context.Context, v *Vault, interval time.Duration, emit func(ObsidianEvent)) (done <-chan struct{}) {
	if interval <= 0 {
		interval = 1200 * time.Millisecond
	}
	ch := make(chan struct{})
	prev := snapshotVault(v)
	go func() {
		defer close(ch)
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				cur := snapshotVault(v)
				evs := diffSnapshots(v, prev, cur, time.Now().UnixMilli())
				prev = cur
				for _, ev := range evs {
					emit(ev)
				}
			}
		}
	}()
	return ch
}
