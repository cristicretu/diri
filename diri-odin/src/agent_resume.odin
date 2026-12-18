package diri

import "core:fmt"
import "core:os"
import "core:strings"

// Opening a conversation an agent saved, in its own CLI.

// The arguments that open conversation `id`, from 1.0's manifests where they name one and from the
// CLIs' own help otherwise. False: this agent has no way to open a conversation by id.
agent_resume_args :: proc(agent: Tui_Agent_Kind, id: string, out: ^[dynamic]string) -> bool {
	if !diri1_is_safe_resume_id(id, agent == .Pi) do return false
	switch agent {
	case .Claude, .Gemini, .Cursor, .Grok, .Droid, .Hermes, .Qoder:
		append(out, "--resume", id)
	case .Codex:
		append(out, "resume", id)
	case .Antigravity:
		append(out, "--conversation", id)
	case .Pi, .Kimi:
		append(out, "--session", id)
	case .OpenCode, .Kilo:
		append(out, "-s", id)
	case .Copilot:
		append(out, fmt.tprintf("--resume=%s", id))
	case .Amp, .Aider, .Cline, .Devin, .Kiro, .Maki, .Shell, .Generic:
		return false
	}
	return true
}

// The whole command, NULL-terminated and without a shell, for a terminal of its own. Returns argc.
// The resume id and $SHELL are allocated with `allocator`.
agent_resume_argv :: proc(
	agent: Tui_Agent_Kind,
	resume_id: string,
	out_argv: ^[6]cstring,
	allocator := context.temp_allocator,
) -> int {
	if out_argv == nil do return 0
	out_argv^ = {}
	if agent == .Shell || agent == .Generic {
		sh, ok := os.lookup_env("SHELL", context.temp_allocator)
		if !ok || len(sh) == 0 || strings.contains_any(sh, "\r\n\x00") {
			sh = "/bin/zsh"
		}
		out_argv[0] = strings.clone_to_cstring(sh, allocator)
		out_argv[1] = "-l"
		return 2
	}
	bin := term_manifest_binary(agent)
	if len(bin) == 0 do return 0
	out_argv[0] = bin
	// Only ever by id. Without one the agent starts fresh.
	args := make([dynamic]string, 0, 4, context.temp_allocator)
	if !agent_resume_args(agent, resume_id, &args) do return 1
	for a, i in args do out_argv[i + 1] = strings.clone_to_cstring(a, allocator)
	return len(args) + 1
}
