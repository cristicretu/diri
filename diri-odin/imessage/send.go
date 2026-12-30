package main

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Static AppleScript sources. Dynamic values (chat GUID, handle, message text,
// file path, caption) are ALWAYS passed via `on run argv` command-line arguments
// and NEVER interpolated into AppleScript source.

const appleScriptSendGroupText = `on run argv
	set chatGuid to item 1 of argv
	set msgText to item 2 of argv
	tell application "Messages"
		send msgText to chat id chatGuid
	end tell
end run`

const appleScriptSendDMText = `on run argv
	set chatGuid to item 1 of argv
	set handleId to item 2 of argv
	set msgText to item 3 of argv
	tell application "Messages"
		if chatGuid is not "" then
			try
				send msgText to chat id chatGuid
				return "sent"
			end try
		end if
		set targetService to 1st account whose service type = iMessage
		set targetBuddy to participant handleId of targetService
		send msgText to targetBuddy
	end tell
end run`

const appleScriptSendChatFile = `on run argv
	set chatGuid to item 1 of argv
	set filePath to item 2 of argv
	set theFile to POSIX file filePath
	tell application "Messages"
		send theFile to chat id chatGuid
	end tell
end run`

const appleScriptSendBuddyFile = `on run argv
	set handleId to item 1 of argv
	set filePath to item 2 of argv
	set theFile to POSIX file filePath
	tell application "Messages"
		set targetService to 1st account whose service type = iMessage
		set targetBuddy to participant handleId of targetService
		send theFile to targetBuddy
	end tell
end run`

const appleScriptSendBuddyText = `on run argv
	set handleId to item 1 of argv
	set msgText to item 2 of argv
	tell application "Messages"
		set targetService to 1st account whose service type = iMessage
		set targetBuddy to participant handleId of targetService
		send msgText to targetBuddy
	end tell
end run`

// ScriptRunner executes an AppleScript via `osascript - <argv...>`.
// Overridable in tests so sending never touches Messages.app during unit tests.
type ScriptRunner func(ctx context.Context, script string, argv []string) error

func defaultOSAScriptRunner(ctx context.Context, script string, argv []string) error {
	args := make([]string, 0, len(argv)+1)
	args = append(args, "-")
	args = append(args, argv...)
	cmd := exec.CommandContext(ctx, "/usr/bin/osascript", args...)
	cmd.Stdin = strings.NewReader(script)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			return fmt.Errorf("Messages.app send failed: %w", err)
		}
		return fmt.Errorf("Messages.app send failed: %s", msg)
	}
	return nil
}

type Sender struct {
	store   *Store
	limiter *SendLimiter
	echo    *EchoTracker
	runFn   ScriptRunner
}

func NewSender(store *Store, limiter *SendLimiter) *Sender {
	if limiter == nil {
		limiter = NewSendLimiter()
	}
	return &Sender{
		store:   store,
		limiter: limiter,
		echo:    NewEchoTracker(),
		runFn:   defaultOSAScriptRunner,
	}
}

func (s *Sender) SendMessage(ctx context.Context, recipient, text string) (map[string]any, error) {
	if strings.TrimSpace(recipient) == "" {
		return nil, fmt.Errorf("recipient is required")
	}
	if strings.TrimSpace(text) == "" {
		return nil, fmt.Errorf("text is required")
	}
	res, err := s.store.ResolveRecipient(recipient)
	if err != nil {
		return nil, err
	}
	if err := s.limiter.Allow(res.ID); err != nil {
		return nil, err
	}

	if res.IsGroup {
		s.echo.RememberPending(res.ID, "", text, false)
		if err := s.runFn(ctx, appleScriptSendGroupText, []string{res.ID, text}); err != nil {
			return nil, err
		}
	} else {
		chatGuid := ""
		if res.HasChat {
			chatGuid = res.ID
		}
		handle := res.Handle
		if handle == "" {
			handle = res.ID
		}
		s.echo.RememberPending(chatGuid, handle, text, false)
		if err := s.runFn(ctx, appleScriptSendDMText, []string{chatGuid, handle, text}); err != nil {
			return nil, err
		}
	}

	return map[string]any{
		"sent":         true,
		"chat_id":      res.ID,
		"display_name": res.DisplayName,
		"is_group":     res.IsGroup,
	}, nil
}

func (s *Sender) SendFile(ctx context.Context, recipient, filePath, caption string) (map[string]any, error) {
	if strings.TrimSpace(recipient) == "" {
		return nil, fmt.Errorf("recipient is required")
	}
	fp := strings.TrimSpace(filePath)
	if fp == "" {
		return nil, fmt.Errorf("file_path is required")
	}
	fp = expandHomePath(fp)
	absPath, err := filepath.Abs(fp)
	if err != nil {
		return nil, fmt.Errorf("invalid file_path: %w", err)
	}
	st, err := os.Stat(absPath)
	if err != nil {
		return nil, fmt.Errorf("file not found: %s", absPath)
	}
	if st.IsDir() {
		return nil, fmt.Errorf("file_path must be a file, not a directory: %s", absPath)
	}

	res, err := s.store.ResolveRecipient(recipient)
	if err != nil {
		return nil, err
	}
	if err := s.limiter.Allow(res.ID); err != nil {
		return nil, err
	}

	// Step 1: Send ONLY the attachment (falling back from chat id to buddy ONLY
	// if the attachment send itself fails, so a caption error can never duplicate the file).
	usedChatID := false
	handle := res.Handle
	if handle == "" {
		handle = res.ID
	}
	s.echo.RememberPending(res.ID, handle, "", true)
	if res.IsGroup {
		if err := s.runFn(ctx, appleScriptSendChatFile, []string{res.ID, absPath}); err != nil {
			return nil, err
		}
		usedChatID = true
	} else if res.HasChat && res.ID != "" {
		if err := s.runFn(ctx, appleScriptSendChatFile, []string{res.ID, absPath}); err == nil {
			usedChatID = true
		} else {
			if err := s.runFn(ctx, appleScriptSendBuddyFile, []string{handle, absPath}); err != nil {
				return nil, err
			}
		}
	} else {
		if err := s.runFn(ctx, appleScriptSendBuddyFile, []string{handle, absPath}); err != nil {
			return nil, err
		}
	}

	// Step 2: Only after the attachment succeeded, send the optional caption on the
	// same route without ever re-sending the attachment if the caption fails.
	if caption != "" {
		s.echo.RememberPending(res.ID, handle, caption, false)
		var capErr error
		if usedChatID {
			capErr = s.runFn(ctx, appleScriptSendGroupText, []string{res.ID, caption})
		} else {
			capErr = s.runFn(ctx, appleScriptSendBuddyText, []string{handle, caption})
		}
		if capErr != nil {
			return nil, fmt.Errorf("file was sent, but caption failed: %w", capErr)
		}
	}

	return map[string]any{
		"sent":         true,
		"chat_id":      res.ID,
		"display_name": res.DisplayName,
		"file_path":    absPath,
		"is_group":     res.IsGroup,
	}, nil
}
