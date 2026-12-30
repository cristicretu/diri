package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: diri-obsidian <vaults|mcp> [flags]")
		os.Exit(2)
	}

	sub := os.Args[1]
	args := os.Args[2:]

	switch sub {
	case "vaults":
		vaults := DiscoverVaults()
		b, _ := json.Marshal(map[string]any{"vaults": vaults})
		_, _ = fmt.Fprintln(os.Stdout, string(b))

	case "mcp":
		fs := flag.NewFlagSet("mcp", flag.ExitOnError)
		vaultPath := fs.String("vault", "", "path to the Obsidian vault directory")
		emitEvents := fs.Bool("emit-events", false, "emit notifications/diri/obsidian_event on vault markdown changes")
		eventsAlias := fs.Bool("events", false, "alias for --emit-events")
		_ = fs.Parse(args)

		v, err := OpenVault(*vaultPath)
		if err != nil {
			fmt.Fprintln(os.Stderr, "diri-obsidian:", err)
			os.Exit(1)
		}

		ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()

		doEvents := *emitEvents || *eventsAlias
		srv := NewMCPServer(v, doEvents, os.Stdout)

		var watchDone <-chan struct{}
		var watchCancel context.CancelFunc
		if doEvents {
			var wctx context.Context
			wctx, watchCancel = context.WithCancel(ctx)
			watchDone = StartWatcher(wctx, v, 1200*time.Millisecond, srv.EmitObsidianEvent)
		}

		err = srv.Serve(ctx, os.Stdin)
		if watchCancel != nil {
			watchCancel()
			<-watchDone
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, "diri-obsidian:", err)
			os.Exit(1)
		}

	default:
		fmt.Fprintf(os.Stderr, "unknown subcommand %q (expected vaults or mcp)\n", sub)
		os.Exit(2)
	}
}
