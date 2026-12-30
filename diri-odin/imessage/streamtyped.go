package main

import (
	"bytes"
	"encoding/binary"
	"strings"
	"unicode/utf8"
)

var (
	streamtypedMagic = []byte("streamtyped")
	nsStringMarker   = []byte("NSString")
	nsMutableMarker  = []byte("NSMutableString")
	stringDataMarker = []byte{0x01, '+'} // typedstream 0x01 0x2b (UTF-8 char* payload)
)

// DecodeAttributedBody extracts plain UTF-8 message text from an Apple
// NSAttributedString binary `streamtyped` (NSArchiver) BLOB stored in
// `message.attributedBody` on modern macOS.
//
// Returns "" safely on empty, truncated, or malformed blobs without panicking.
func DecodeAttributedBody(blob []byte) string {
	if len(blob) == 0 {
		return ""
	}
	magicIdx := bytes.Index(blob, streamtypedMagic)
	if magicIdx < 0 {
		return ""
	}
	rest := blob[magicIdx+len(streamtypedMagic):]

	// Locate the NSString (or NSMutableString) class header that precedes the
	// string instance data. In typedstream archives, NSMutableString is always
	// followed by its superclass NSString (or a backreference), and both appear
	// strictly before the UTF-8 payload bytes.
	start := -1
	if idx := bytes.Index(rest, nsStringMarker); idx >= 0 {
		start = idx + len(nsStringMarker)
	} else if idx := bytes.Index(rest, nsMutableMarker); idx >= 0 {
		start = idx + len(nsMutableMarker)
	}
	if start < 0 || start >= len(rest) {
		return ""
	}

	tail := rest[start:]
	// The type descriptor for the string body is `0x01 0x2b` ("\x01+"), usually
	// within a few bytes of the NSString class name (e.g. `01 94 84 01 2b`).
	plusIdx := bytes.Index(tail, stringDataMarker)
	if plusIdx < 0 {
		return ""
	}
	pos := plusIdx + len(stringDataMarker)
	if pos >= len(tail) {
		return ""
	}

	// Read typedstream integer byte-length:
	//   < 0x80: single-byte length (0..127)
	//   0x81:   2-byte little-endian uint16
	//   0x82:   4-byte little-endian uint32
	//   0x83:   4-byte little-endian uint32 (rare)
	var strLen int
	tag := tail[pos]
	pos++
	switch {
	case tag < 0x80:
		strLen = int(tag)
	case tag == 0x81:
		if pos+2 > len(tail) {
			return ""
		}
		strLen = int(binary.LittleEndian.Uint16(tail[pos : pos+2]))
		pos += 2
	case tag == 0x82 || tag == 0x83:
		if pos+4 > len(tail) {
			return ""
		}
		n := binary.LittleEndian.Uint32(tail[pos : pos+4])
		if n > uint32(len(tail)-pos-4) {
			return ""
		}
		strLen = int(n)
		pos += 4
	default:
		return ""
	}

	if strLen <= 0 || pos+strLen > len(tail) {
		return ""
	}
	raw := tail[pos : pos+strLen]
	if !utf8.Valid(raw) {
		return cleanMessageText(strings.ToValidUTF8(string(raw), ""))
	}
	return cleanMessageText(string(raw))
}

// cleanMessageText strips Apple's inline-attachment Object Replacement Character
// (U+FFFC) when present so attachment-only messages don't render replacement boxes.
func cleanMessageText(s string) string {
	if !strings.ContainsRune(s, '\ufffc') {
		return s
	}
	cleaned := strings.ReplaceAll(s, "\ufffc", "")
	return strings.TrimSpace(cleaned)
}
