# MCP tools

> Every tool agents can use in Diri to open sessions, talk to each other, write notes, set schedules and react to events in other apps.

Agents see these tools under the server name `diri`. You don’t call them yourself. Ask for what you want and the agent picks one. [MCP server](/docs/mcp/) explains which agents have them.

## Sessions

### `diri_open_session`

Opens a session: a chat, an agent in a terminal, a plain terminal, a browser page or a note. It goes under the session that opened it.

| Argument | Type | Notes |
| --- | --- | --- |
| `kind` | `chat`, `claude`, `codex`, `gemini`, `agy`, `pi`, `opencode`, `cursor`, `amp`, `terminal`, `shell`, `browser`, `note` | Session kind (defaults to chat). |
| `url` | string | Initial URL when kind is browser. |
| `note_id` | string | Existing note ID to open when kind is note. |
| `model_id` | string | Model ID or a name such as `@Opus` or `@Codex`. |
| `cwd` | string | Working directory for the new session. |
| `project` | string | Project name or root path. |
| `group_idx` | integer | Explicit sidebar project group index. |
| `title` | string | Optional initial session title. |
| `prompt` | string | Optional initial prompt to run immediately. |
| `parent_session_id` | string | Parent session ID to indent this child session under. |
| `worktree` | boolean | Not working yet: the session opens in the project folder. Make the worktree first and pass it as `cwd`. |
| `branch` | string | Not working yet, like `worktree`. |
| `base` | string | Not working yet, like `worktree`. |
| `split` | `none`, `left`, `right`, `bottom` | Optionally open the new session directly in a split pane. |
| `host` | string | Run the chat on this host (a name from diri_list_hosts) in its checkout of the project. Chat kind only; the agent uses that host's own login. |
| `result_schema` | object | Chat only: JSON Schema its result must match. |

### `diri_open_sessions`

Opens several chats at once, each under the session that asked. Give a list, or a count with one shared prompt.

| Argument | Type | Notes |
| --- | --- | --- |
| `sessions` | array of objects | Per-session diri_open_session arguments; shared arguments fill what an item leaves out. |
| `count` | integer | Number of sessions when sessions is omitted (max 20). |
| `host` | string | Host for every session (from diri_list_hosts). |
| `model_id` | string | Model ID or a name such as `@Opus`. |
| `prompt` | string | Prompt for every session; {n} is the index. |
| `title` | string | Title for every session; {n} is the index. |
| `cwd` | string | Working directory (the project on this Mac). |
| `parent_session_id` | string | Parent session ID (defaults to the calling session). |
| `result_schema` | object |  |

### `diri_list_sessions`

Lists your projects and their sessions: title, model, folder, whether each is working, and which one started it.

| Argument | Type | Notes |
| --- | --- | --- |
| `include_archived` | boolean | Include archived sessions (default false). |
| `running_only` | boolean | Return only currently running sessions. |
| `project` | string | Filter by project name or path substring. |
| `parent_session_id` | string | Filter to direct children of this parent session ID. |

### `diri_read_session`

Reads the latest messages, the status and the final answer of a session.

| Argument | Type | Notes |
| --- | --- | --- |
| `session_id` | string | **Required.** Session ID to inspect. |
| `last_n` | integer | Number of recent messages to return (default 10). |
| `include_steps` | boolean | Include tool/reasoning step labels (default false). |
| `max_chars` | integer | Maximum text budget in bytes (default 16000). |

### `diri_send_message`

Sends a message to another session.

| Argument | Type | Notes |
| --- | --- | --- |
| `session_id` | string | **Required.** Target session ID. |
| `prompt` | string | **Required.** Prompt text to send. |
| `steer` | boolean | Deliver the message during the session's current turn instead of after it (default false). |
| `model_id` | string | Optional model ID or a name such as `@Opus` override for this turn. |
| `post_to_parent` | boolean | Relay the reply inline into the parent chat thread. |
| `reply_to_preview` | string | Optional short preview quote shown above cross-agent replies. |

### `diri_wait_for_session`

Waits until a session finishes its turn, then returns its answer. Given several sessions, it returns as soon as any of them finishes.

| Argument | Type | Notes |
| --- | --- | --- |
| `session_id` | string |  |
| `session_ids` | string array |  |
| `timeout_s` | number | Default 300. |
| `poll_ms` | integer | Default 120. |
| `mode` | `wait`, `notify`, `cancel` |  |

### `diri_close_session`

Stops and closes a session. An agent cannot close its own.

| Argument | Type | Notes |
| --- | --- | --- |
| `session_id` | string | **Required.** ID of the session to close. |
| `force` | boolean | Force stop if currently running. |

### `diri_tag_agent`

Asks another agent something. Its answer comes back into the chat, and its session goes under the one that asked.

| Argument | Type | Notes |
| --- | --- | --- |
| `agent` | string | **Required.** Target agent or model handle (such as `@Codex` or `@Claude`). |
| `prompt` | string | **Required.** Prompt or question for the tagged agent. |
| `parent_session_id` | string | Parent thread ID (defaults to calling session). |
| `cwd` | string | Working directory override. |
| `split` | `none`, `left`, `right`, `bottom` | Optionally open the tagged child session in a split pane. |
| `wait` | boolean | Wait for the tagged agent to complete its turn and return its reply. |
| `timeout_s` | number | Timeout in seconds when wait is true (default 180). |

### `diri_list_hosts`

Lists your connected remote machines and how many chats run on each.

No arguments.


## Parents and children

### `diri_whoami`

Tells an agent which session it is in, which session started it, and which ones it started.

No arguments.

### `diri_list_children`

Lists the sessions a session has started.

| Argument | Type | Notes |
| --- | --- | --- |
| `parent_session_id` | string | Parent session ID (defaults to calling session). |
| `include_archived` | boolean | Include archived child sessions. |

### `diri_report_to_parent`

Sends a result, an update or a problem to the session that started this one.

| Argument | Type | Notes |
| --- | --- | --- |
| `summary` | string | **Required.** Concise summary of the result or update. |
| `status` | `update`, `done`, `blocked`, `failed` | Completion status (default done). |
| `details` | string | Optional supporting details. |
| `parent_session_id` | string | Explicit parent session ID override. |

### `diri_submit_result`

Hands in a result in the shape the parent session asked for. Diri checks the shape and says what to fix.

| Argument | Type | Notes |
| --- | --- | --- |
| `result` | any | **Required.** |

### `diri_set_parent`

Moves a session under another one in the sidebar, or back to the top level.

| Argument | Type | Notes |
| --- | --- | --- |
| `parent_session_id` | string | **Required.** The new parent. Empty string: top level. |
| `session_id` | string | Session to move (defaults to the calling session). |


## The window

### `diri_split_pane`

Puts a session beside the one you are looking at, on the left, right or bottom. It can be an existing session or a new one.

| Argument | Type | Notes |
| --- | --- | --- |
| `direction` | `left`, `right`, `bottom` | **Required.** Side of the workspace to place the split pane. |
| `session_id` | string | Existing session ID to place in the split pane. |
| `target_session_id` | string | Anchor session ID to split alongside (defaults to active/caller session). |
| `kind` | `chat`, `claude`, `codex`, `gemini`, `agy`, `pi`, `opencode`, `cursor`, `amp`, `terminal`, `shell` | Kind of new session to open if session_id is omitted. |
| `model_id` | string | Model ID or a name such as `@Opus` for a newly opened split session. |
| `cwd` | string | Working directory for a newly opened split session. |
| `prompt` | string | Initial prompt for a newly opened split session. |

### `diri_open_browser`

Opens a web page in Diri’s browser, beside the session or on its own.

| Argument | Type | Notes |
| --- | --- | --- |
| `url` | string | **Required.** URL to load (e.g. http://localhost:3000 or https://...). |
| `split` | `right`, `left`, `bottom`, `none` | Where to place the browser pane (default right). |
| `title` | string | Optional tab title override. |
| `target_session_id` | string | Anchor session ID to split alongside (defaults to calling session). |


## Notes

### `diri_notes_list`

Lists your notes.

| Argument | Type | Notes |
| --- | --- | --- |
| `project_path` | string | Optional project path or title filter. |

### `diri_notes_read`

Reads a note, as Markdown and as a list of blocks with their IDs.

| Argument | Type | Notes |
| --- | --- | --- |
| `note_id` | string | **Required.** ID of the note to read. |

### `diri_notes_create`

Creates a note from Markdown or from blocks, and can open it beside you.

| Argument | Type | Notes |
| --- | --- | --- |
| `title` | string | **Required.** Note title. |
| `icon` | string | Optional emoji or icon tag. |
| `project_path` | string | Optional owning project path. |
| `markdown` | string | Initial Markdown content parsed into native blocks. |
| `blocks` | any array | Optional array of typed block objects {type, text, detail, lang, icon, checked, indent}. |
| `open_in_split` | `right`, `left`, `bottom`, `tab`, `none` | Open the note live in the app (default right). |

### `diri_notes_append`

Adds to a note, at the end or after a given block. An open note updates as you watch.

| Argument | Type | Notes |
| --- | --- | --- |
| `note_id` | string | **Required.** Target note ID. |
| `markdown` | string | Markdown to parse and append. |
| `blocks` | any array | Typed block objects {type, text, detail, lang, icon, checked, indent}. |
| `after_block_id` | string | Optional block ID to insert immediately after. |

### `diri_notes_update_block`

Changes one block, such as its text or whether a to-do is ticked. It can also rename the note.

| Argument | Type | Notes |
| --- | --- | --- |
| `note_id` | string | **Required.** Target note ID. |
| `block_id` | string | **Required.** Target block ID. |
| `type` | string | Optional new block type. |
| `text` | string | Optional new text content. |
| `checked` | boolean | Optional checkbox state for todo_item. |
| `lang` | string | Optional language for code_block. |
| `detail` | string | Optional body detail for toggle blocks. |
| `icon` | string | Optional callout icon. |
| `title` | string | Optional note title update. |

### `diri_notes_delete_block`

Removes one block from a note.

| Argument | Type | Notes |
| --- | --- | --- |
| `note_id` | string | **Required.** Target note ID. |
| `block_id` | string | **Required.** Target block ID to remove. |

### `diri_notes_replace`

Replaces everything in a note with new Markdown.

| Argument | Type | Notes |
| --- | --- | --- |
| `note_id` | string | **Required.** Target note ID. |
| `markdown` | string | **Required.** Complete replacement Markdown. |
| `title` | string | Optional updated note title. |


## Schedules

### `diri_schedule_agent`

Schedules an agent, or changes an existing schedule. Runs continue one session, so an agent can see what it did last time.

| Argument | Type | Notes |
| --- | --- | --- |
| `prompt` | string | Self-contained task for each run. |
| `when` | string | When, in words: every weekday at 9:00, every 2 hours, tomorrow at 8:00, in 30 minutes. |
| `cron` | string | Five-field cron in local time, instead of when. |
| `in_minutes` | number | One run this many minutes from now. |
| `at_ms` | number | One run at this epoch time in ms. |
| `name` | string | Short name shown in the sidebar (default: from the prompt). |
| `cwd` | string | Working directory (default: this session's). |
| `model_id` | string | Model ID or @alias (default: this session's). |
| `host` | string | Run on this host (from diri_list_hosts); default: this session's. |
| `wake_mac` | boolean | Wake a sleeping Mac for each run. |
| `paused` | boolean | Create or set paused. |
| `schedule_id` | string | Edit this schedule instead of creating one. |

### `diri_list_schedules`

Lists schedules with their next run and how recent runs went.

No arguments.

### `diri_delete_schedule`

Deletes a schedule. The sessions its runs opened stay.

| Argument | Type | Notes |
| --- | --- | --- |
| `schedule_id` | string | **Required.** ID from diri_list_schedules. |


## Events from other apps

### `diri_list_event_sources`

Lists the apps and folders connected in Settings › Events and whether each is working. It never returns tokens.

No arguments.

### `diri_connect_source`

Watches a folder or a Git repository. You connect everything that needs a token or a secret yourself, in Settings › Events.

| Argument | Type | Notes |
| --- | --- | --- |
| `kind` | `folder`, `git`, `slack`, `github`, `linear`, `sentry`, `vercel`, `webhook`, `command` | **Required.** |
| `path` | string | Folder or repo path (folder, git). |
| `pattern` | string | Only files matching, e.g. *.md (folder). |
| `name` | string | Source name (default: from the path). |

### `diri_create_route`

Starts an agent whenever something happens in a connected app, such as a mention in Slack or a new pull request.

| Argument | Type | Notes |
| --- | --- | --- |
| `source` | string | **Required.** Source name from diri_list_event_sources, or its kind (slack, github…) when only one is connected. |
| `event` | string | **Required.** Event type, * allowed: app_mention, message.im (Slack); pull_request.opened, issue_comment.*, push (GitHub); issue.*, comment.* (Linear); deployment.error (Vercel); git.commit, git.branch; command.failed; *. |
| `filter` | array of objects | Only events matching every condition. Each item: `field`, `op`, `value`. |
| `project` | string | Project name from the sidebar, or a folder path (default: this session's). |
| `agent` | string | Model ID or name, e.g. claude, codex, opus (default: this session's). |
| `prompt` | string | Instructions sent with each event. {{text}}, {{sender}}, {{channel}}, {{title}}, {{url}} insert the event's fields. Default: the event as it arrived. |
| `sessions` | `per_conversation`, `one_session` | per_conversation (default): one session per Slack thread, PR or issue. one_session: every event goes to the same session. |
| `name` | string | Short name shown in Settings (default: from the trigger). |
| `on` | boolean | Create it turned off with false. |

### `diri_update_route`

Changes a route, or turns it on or off. Only the fields given change.

| Argument | Type | Notes |
| --- | --- | --- |
| `route_id` | string | **Required.** ID from diri_list_routes. |
| `source` | string |  |
| `event` | string |  |
| `filter` | array of objects |  |
| `project` | string |  |
| `agent` | string |  |
| `prompt` | string |  |
| `sessions` | `per_conversation`, `one_session` |  |
| `name` | string |  |
| `on` | boolean |  |

### `diri_list_routes`

Lists routes, each with a sentence that says what it does.

No arguments.

### `diri_delete_route`

Deletes a route. The sessions it started stay.

| Argument | Type | Notes |
| --- | --- | --- |
| `route_id` | string | **Required.** ID from diri_list_routes. |

### `diri_list_route_runs`

Lists recent events a route received, what happened with each, and the session it started.

| Argument | Type | Notes |
| --- | --- | --- |
| `route_id` | string | One route (default: all routes). |
| `limit` | integer | Default 10, at most 50. |

### `diri_events_log`

Lists recent events from every connected app and what happened with each.

| Argument | Type | Notes |
| --- | --- | --- |
| `limit` | integer | Maximum number of log entries to return (default 30). |
| `source` | string | Optional source name filter. |
| `outcome` | string | Optional outcome filter. |

### `diri_events_replay`

Sends a past event through your routes again.

| Argument | Type | Notes |
| --- | --- | --- |
| `log_id` | string | **Required.** Event log entry ID to replay. |

### `diri_events_reply`

Writes a reply to Slack, GitHub, Linear or a webhook. Unless the route sends without asking, it waits for your OK.

| Argument | Type | Notes |
| --- | --- | --- |
| `text` | string | **Required.** Draft reply text to propose or send. |
| `action_kind` | `slack_reply`, `github_comment`, `linear_comment`, `webhook_post` | Outbound reply channel type. |
| `source_name` | string | Configured source name holding credentials. |
| `target_label` | string | Short human-readable destination label (e.g. Reply to Slack #eng-bugs). |
| `channel_or_url` | string | Slack channel ID, GitHub comments API URL, or Webhook URL. |
| `thread_ts_or_ref` | string | Slack thread_ts, GitHub repo#num, or Linear issue ID. |
| `thread_id` | string | Optional Diri thread ID override (defaults to calling session). |
