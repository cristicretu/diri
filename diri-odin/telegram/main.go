package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
)

func defaultDataDir() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".diri-odin", "telegram", "default")
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: diri-telegram <mcp|pair|status|logout|version> [--data-dir DIR]")
		os.Exit(2)
	}
	sub := os.Args[1]
	fs := flag.NewFlagSet(sub, flag.ExitOnError)
	dataDir := fs.String("data-dir", defaultDataDir(), "local state directory")
	emitEvents := fs.Bool("emit-events", false, "emit incoming Telegram message notifications over MCP stdio")
	eventsAlias := fs.Bool("events", false, "alias for --emit-events")
	_ = fs.Parse(os.Args[2:])

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	switch sub {
	case "version", "--version":
		fmt.Printf("diri-telegram %s\n", ServerVersion)

	case "status":
		if m, ok := ReadPairedMeta(*dataDir); ok {
			emitJSONStdout(map[string]any{
				"paired":   true,
				"user_id":  m.UserID,
				"username": m.Username,
				"phone":    m.Phone,
				"name":     m.Name,
			})
		} else {
			emitJSONStdout(map[string]any{"paired": false})
		}

	case "pair":
		if err := RunPair(ctx, *dataDir, os.Stdin, emitJSONStdout); err != nil {
			emitJSONStdout(map[string]any{"state": "error", "message": err.Error()})
			os.Exit(1)
		}

	case "logout":
		if err := RunLogout(ctx, *dataDir); err != nil {
			fmt.Fprintf(os.Stderr, "logout failed: %v\n", err)
			os.Exit(1)
		}
		emitJSONStdout(map[string]any{"logged_out": true})

	case "mcp":
		var srv *MCPServer
		client, err := NewTGClient(ctx, *dataDir, func(ev IncomingEvent) {
			if srv != nil {
				srv.EmitIncomingEvent(ev)
			}
		})
		if err != nil {
			fmt.Fprintf(os.Stderr, "init failed: %v\n", err)
			os.Exit(1)
		}
		defer client.Close()
		srv = NewMCPServer(client, *emitEvents || *eventsAlias, os.Stdout)
		if client.IsPaired() {
			go func() {
				_ = client.ConnectIfPaired(ctx)
			}()
		}
		if err := srv.Serve(ctx, os.Stdin); err != nil {
			os.Exit(1)
		}

	default:
		fmt.Fprintf(os.Stderr, "unknown command: %s\n", sub)
		os.Exit(2)
	}
}
