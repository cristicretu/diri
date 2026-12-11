#+build !darwin
package diri

// Reading which conversation a terminal agent is in needs macOS's libproc; elsewhere the id it
// started with stands.
tc_conversation :: proc(agent: Tui_Agent_Kind, pgid: i32, claude_home: string) -> string {
	return ""
}
