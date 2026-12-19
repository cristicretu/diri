// The app describes its tools to agents. These are the same tools described to people, for /docs/mcp-tools/.
// To refresh: save the app's `tools/list` reply as docs-src/mcp-tools.json. A tool with no words here fails the build.
export const WORDS = {
  diri_list_sessions: 'Lists your projects and their sessions: title, model, folder, whether each is working, and which one started it.',
  diri_open_session: 'Opens a session: a chat, an agent in a terminal, a plain terminal, a browser page or a note. It goes under the session that opened it.',
  diri_open_sessions: 'Opens several chats at once, each under the session that asked. Give a list, or a count with one shared prompt.',
  diri_list_hosts: 'Lists your connected remote machines and how many chats run on each.',
  diri_close_session: 'Stops and closes a session. An agent cannot close its own.',
  diri_split_pane: 'Puts a session beside the one you are looking at, on the left, right or bottom. It can be an existing session or a new one.',
  diri_send_message: 'Sends a message to another session.',
  diri_tag_agent: 'Asks another agent something. Its answer comes back into the chat, and its session goes under the one that asked.',
  diri_read_session: 'Reads the latest messages, the status and the final answer of a session.',
  diri_wait_for_session: 'Waits until a session finishes its turn, then returns its answer. Given several sessions, it returns as soon as any of them finishes.',
  diri_whoami: 'Tells an agent which session it is in, which session started it, and which ones it started.',
  diri_list_children: 'Lists the sessions a session has started.',
  diri_report_to_parent: 'Sends a result, an update or a problem to the session that started this one.',
  diri_submit_result: 'Hands in a result in the shape the parent session asked for. Diri checks the shape and says what to fix.',
  diri_set_parent: 'Moves a session under another one in the sidebar, or back to the top level.',
  diri_open_browser: 'Opens a web page in Diri’s browser, beside the session or on its own.',
  diri_notes_list: 'Lists your notes.',
  diri_notes_read: 'Reads a note, as Markdown and as a list of blocks with their IDs.',
  diri_notes_create: 'Creates a note from Markdown or from blocks, and can open it beside you.',
  diri_notes_append: 'Adds to a note, at the end or after a given block. An open note updates as you watch.',
  diri_notes_update_block: 'Changes one block, such as its text or whether a to-do is ticked. It can also rename the note.',
  diri_notes_delete_block: 'Removes one block from a note.',
  diri_notes_replace: 'Replaces everything in a note with new Markdown.',
  diri_schedule_agent: 'Schedules an agent, or changes an existing schedule. Runs continue one session, so an agent can see what it did last time.',
  diri_list_schedules: 'Lists schedules with their next run and how recent runs went.',
  diri_delete_schedule: 'Deletes a schedule. The sessions its runs opened stay.',
  diri_list_event_sources: 'Lists the apps and folders connected in Settings › Events and whether each is working. It never returns tokens.',
  diri_connect_source: 'Watches a folder or a Git repository. You connect everything that needs a token or a secret yourself, in Settings › Events.',
  diri_create_route: 'Starts an agent whenever something happens in a connected app, such as a mention in Slack or a new pull request.',
  diri_update_route: 'Changes a route, or turns it on or off. Only the fields given change.',
  diri_list_routes: 'Lists routes, each with a sentence that says what it does.',
  diri_delete_route: 'Deletes a route. The sessions it started stay.',
  diri_list_route_runs: 'Lists recent events a route received, what happened with each, and the session it started.',
  diri_events_log: 'Lists recent events from every connected app and what happened with each.',
  diri_events_replay: 'Sends a past event through your routes again.',
  diri_events_reply: 'Writes a reply to Slack, GitHub, Linear or a webhook. Unless the route sends without asking, it waits for your OK.',
};

// Nicknames and wording that only make sense inside the app.
export const plainArg = text => text
  .replace(/@mention alias \(e\.g\.[^)]*\)/g, 'a name such as `@Opus` or `@Codex`')
  .replace(/\(e\.g\. @Codex, @Astra[^)]*\)/g, '(such as `@Codex` or `@Claude`)')
  .replace(/@mention alias/g, 'a name such as `@Opus`')
  .replace('Create a fresh git worktree for isolated parallel work.', 'Not working yet: the session opens in the project folder. Make the worktree first and pass it as `cwd`.')
  .replace(/(Branch name|Starting git ref) when worktree is true\./g, 'Not working yet, like `worktree`.')
  .replace(/GUI/g, 'app').replace(/\bgit ref\b/g, 'Git branch or commit');
