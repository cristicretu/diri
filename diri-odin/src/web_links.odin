package diri

import "core:strings"
import "core:testing"

// Web addresses typed or pasted into a message. Replies and markdown prompts find them while
// parsing (words_md.odin); a plain sent message finds them word by word as it draws
// (words_layout_or_draw_spans, bidi_split_word, draw_mention_flow), so a link never changes
// how the message wraps.

// Where the http(s) address starting at s[i] ends, or 0 when none does. Sentence punctuation after
// it stays out, and so does a closing bracket the address did not open: "(https://a.dev)" ends
// before the ")", ".../Orchard_(farm)" keeps it.
web_link_end :: proc(s: string, i: int) -> int {
	r := s[i:]
	head := 0
	if len(r) > 8 && r[:8] == "https://" do head = 8
	else if len(r) > 7 && r[:7] == "http://" do head = 7
	if head == 0 do return 0
	round, square := 0, 0
	end := head
	scan: for end < len(r) {
		switch c := r[end]; c {
		case 0 ..= ' ', '"', '<', '>', '`':
			break scan
		case '(': round += 1
		case ')':
			if round == 0 do break scan
			round -= 1
		case '[': square += 1
		case ']':
			if square == 0 do break scan
			square -= 1
		case 0xE3, 0xEF: // full-width punctuation: 、。「」 (U+3000..303F), ，！（） (U+FF00..FF3F)
			if end + 1 < len(r) && ((c == 0xE3 && r[end + 1] == 0x80) || (c == 0xEF && r[end + 1] == 0xBC)) do break scan
		}
		end += 1
	}
	trim: for end > head {
		for p in ([?]string{".", ",", ";", ":", "!", "?", "'", "،", "؛", "؟", "۔", "”", "’", "…"}) {
			if !strings.has_suffix(r[head:end], p) do continue
			end -= len(p)
			continue trim
		}
		break
	}
	return end > head ? i + end : 0
}

// The first web address in one word of a message, as word[a:b]. It may follow punctuation or a
// script written without spaces, but not a letter or digit ("xhttps://").
web_link_in_word :: proc(word: string) -> (a, b: int, ok: bool) {
	if len(word) < 8 do return
	for i in 0 ..= len(word) - 8 {
		if word[i] != 'h' do continue
		if i > 0 {
			p := word[i - 1]
			if (p >= '0' && p <= '9') || (p >= 'A' && p <= 'Z') || (p >= 'a' && p <= 'z') do continue
		}
		if e := web_link_end(word, i); e > 0 do return i, e, true
	}
	return
}

@(test)
test_web_link_in_word :: proc(t: ^testing.T) {
	Case :: struct {word, url: string}
	for c in ([?]Case{
		{"https://diri.sh", "https://diri.sh"},
		{"http://localhost:3000/a?b=1&c=2#d", "http://localhost:3000/a?b=1&c=2#d"},
		{"(https://diri.sh/docs),", "https://diri.sh/docs"},
		{"https://diri.sh/docs/.", "https://diri.sh/docs/"},
		{"https://diri.sh?!", "https://diri.sh"},
		{"<https://diri.sh>", "https://diri.sh"},
		{"\"https://diri.sh\"", "https://diri.sh"},
		{"https://en.wikipedia.org/wiki/Orchard_(farm)", "https://en.wikipedia.org/wiki/Orchard_(farm)"},
		{"(https://en.wikipedia.org/wiki/Orchard_(farm))", "https://en.wikipedia.org/wiki/Orchard_(farm)"},
		{"see:https://diri.sh", "https://diri.sh"},
		{"看https://diri.sh/docs，谢谢", "https://diri.sh/docs"},
		{"“https://diri.sh/docs”…", "https://diri.sh/docs"},
		{"xhttps://diri.sh", ""},
		{"https://", ""},
		{"https://.", ""},
		{"http", ""},
		{"src/app.ts:42", ""},
		{"javascript:alert(1)", ""},
	}) {
		a, b, ok := web_link_in_word(c.word)
		testing.expectf(t, ok == (len(c.url) > 0) && c.word[a:b] == c.url, "%q: %q", c.word, c.word[a:b])
	}
}
