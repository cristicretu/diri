package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: diri-imessage <status|mcp|version> [--db PATH] [--contacts-dir PATH] [--emit-events]")
		os.Exit(2)
	}
	sub := os.Args[1]
	fs := flag.NewFlagSet(sub, flag.ExitOnError)
	dbPath := fs.String("db", DefaultChatDBPath(), "path to Messages chat.db")
	contactsDir := fs.String("contacts-dir", DefaultContactsDir(), "path to AddressBook directory")
	emitEvents := fs.Bool("emit-events", false, "poll chat.db and emit incoming iMessage notifications over MCP stdio")
	eventsAlias := fs.Bool("events", false, "alias for --emit-events")
	_ = fs.Parse(os.Args[2:])

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	switch sub {
	case "version", "--version":
		fmt.Printf("diri-imessage %s\n", ServerVersion)

	case "status":
		ok, errMsg := CheckAccessible(*dbPath)
		emitJSONStdout(map[string]any{
			"accessible": ok,
			"error":      errMsg,
		})

	case "mcp":
		store := NewStore(*dbPath, *contactsDir)
		defer store.Close()
		sender := NewSender(store, NewSendLimiter())
		srv := NewMCPServer(store, sender, *emitEvents || *eventsAlias, os.Stdout)
		if err := srv.Serve(ctx, os.Stdin); err != nil {
			os.Exit(1)
		}

	default:
		fmt.Fprintf(os.Stderr, "unknown command: %s\n", sub)
		os.Exit(2)
	}
}
