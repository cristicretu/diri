#!/usr/bin/env python3
# A fake Agent Client Protocol agent for acp_tests.odin. Speaks ACP v1 (JSON-RPC 2.0, one message
# per line) on stdio. Every line it receives is appended to $ACP_FAKE_LOG. The prompt text picks
# the scenario:
#   full      thoughts, text, tool calls (read, execute with a permission request, edit with a
#             diff, a failing call), plan, usage and ignored update kinds, then "Done."
#   autoperm  one permission request, answered by the driver's own policy
#   cancel    streams "Working", then waits for session/cancel and stops with "cancelled"
#   anything else  replies with that text
# It also sends malformed lines and an fs request the client declined, to prove neither breaks
# the turn. session/load of "sess-1" replays history first; any other id is refused.
import json
import os
import sys

LOG = os.environ.get("ACP_FAKE_LOG", "/dev/null")
SID = "sess-1"
# With $ACP_FAKE_MODELS it offers models; "broken/..." is listed but refused.
MODELS = os.environ.get("ACP_FAKE_MODELS", "").split()
# With $ACP_FAKE_EFFORTS it offers a thought_level configOption (like OpenCode) once a non-first model
# is selected, or immediately if only one model is offered.
EFFORTS = os.environ.get("ACP_FAKE_EFFORTS", "").split()
CUR_MODEL = MODELS[0] if MODELS else ""
CUR_EFFORT = EFFORTS[0] if EFFORTS else ""


def offers():
    if not MODELS and not EFFORTS:
        return {}
    opts = []
    if MODELS:
        opts.append({"id": "mdl", "category": "model", "type": "select", "currentValue": CUR_MODEL,
                     "options": [{"value": m, "name": m.title()} for m in MODELS]})
    if EFFORTS and (not MODELS or len(MODELS) == 1 or CUR_MODEL != MODELS[0]):
        opts.append({"id": "effort", "name": "Effort", "category": "thought_level", "type": "select",
                     "currentValue": CUR_EFFORT,
                     "options": [{"value": e, "name": e.title()} for e in EFFORTS] + [{"value": "default", "name": "Default"}]})
    return {"configOptions": opts}


def log(line):
    with open(LOG, "a") as f:
        f.write(line.rstrip("\n") + "\n")


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def raw(text):
    sys.stdout.write(text + "\n")
    sys.stdout.flush()


def update(u, sid=SID):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": u}})


def text(kind, t):
    update({"sessionUpdate": kind, "content": {"type": "text", "text": t}})


def read():
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    log(line)
    return json.loads(line)


def wait_for(pred):
    while True:
        m = read()
        if pred(m):
            return m


def run_full():
    text("agent_thought_chunk", "**Planning** the ")
    text("agent_thought_chunk", "change to main.rs")
    text("agent_message_chunk", "Looking at the code.")
    update({"sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Read file", "kind": "read",
            "status": "pending", "locations": [{"path": "/repo/src/main.rs"}]})
    update({"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed"})
    update({"sessionUpdate": "tool_call", "toolCallId": "t2", "title": "`npm test`", "kind": "execute",
            "status": "pending", "rawInput": {"command": ["bash", "-lc", "npm test"]}})
    send({"jsonrpc": "2.0", "id": 77, "method": "session/request_permission", "params": {
        "sessionId": SID,
        "toolCall": {"toolCallId": "t2", "title": "`npm test`", "kind": "execute", "rawInput": {"command": "npm test"}},
        "options": [
            {"optionId": "allow-once", "name": "Allow", "kind": "allow_once"},
            {"optionId": "allow-always", "name": "Always allow", "kind": "allow_always"},
            {"optionId": "reject-once", "name": "Reject", "kind": "reject_once"},
        ]}})
    wait_for(lambda m: m.get("id") == 77 and "method" not in m)
    update({"sessionUpdate": "tool_call_update", "toolCallId": "t2", "status": "in_progress"})
    update({"sessionUpdate": "tool_call_update", "toolCallId": "t2", "status": "completed",
            "content": [{"type": "content", "content": {"type": "text", "text": "ok"}}]})
    update({"sessionUpdate": "tool_call", "toolCallId": "t3", "title": "Write new.txt", "kind": "edit",
            "status": "completed", "content": [{"type": "diff", "path": "/repo/docs/new.txt", "oldText": None, "newText": "hi"}]})
    update({"sessionUpdate": "tool_call", "toolCallId": "t4", "title": "false", "kind": "execute", "status": "pending",
            "rawInput": {"command": "false"}})
    update({"sessionUpdate": "tool_call_update", "toolCallId": "t4", "status": "failed"})
    update({"sessionUpdate": "plan", "entries": [
        {"content": "Read the code", "priority": "high", "status": "completed"},
        {"content": "Fix the bug", "priority": "high", "status": "in_progress"},
        {"content": "Run tests", "priority": "medium", "status": "pending"}]})
    update({"sessionUpdate": "usage_update", "used": 1200, "size": 200000})
    update({"sessionUpdate": "available_commands_update", "availableCommands": [{"name": "init", "description": "x"}]})
    update({"sessionUpdate": "current_mode_update", "currentModeId": "code"})
    update({"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": "ECHO"}})
    update({"sessionUpdate": "some_future_update", "x": 1})
    update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "OTHER SESSION"}}, sid="nope")
    text("agent_message_chunk", "Done.")


def main():
    while True:
        m = read()
        method = m.get("method")
        mid = m.get("id")
        if method == "initialize":
            raw("this is not json")
            raw('{"jsonrpc":"2.0","method":"session/update"')
            raw('{"jsonrpc":"2.0","method":"session/update"}')
            raw("[1,2,3]")
            raw('{"jsonrpc":"2.0","id":999,"result":{}}')
            send({"jsonrpc": "2.0", "id": "x1", "method": "fs/read_text_file", "params": {"sessionId": SID, "path": "/etc/hosts"}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}, "authMethods": []}})
        elif method == "session/new":
            update({"sessionUpdate": "available_commands_update", "availableCommands": [
                {"name": "init", "description": "Create AGENTS.md", "input": None},
                {"name": "review", "description": "Review changes", "input": {"hint": "<target>"}}]})
            send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": SID, **offers()}})
        elif method == "session/load":
            if m["params"]["sessionId"] != SID:
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32002, "message": "Session not found"}})
                continue
            text("user_message_chunk", "old question")
            text("agent_message_chunk", "OLD REPLAY")
            send({"jsonrpc": "2.0", "id": mid, "result": offers() or None})
        elif method == "session/set_config_option" and (MODELS or EFFORTS):
            global CUR_MODEL, CUR_EFFORT
            cid = m["params"].get("configId", "")
            val = m["params"].get("value", "")
            if cid == "effort" and EFFORTS:
                if val not in EFFORTS and val != "default":
                    send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "effort not found"}})
                else:
                    CUR_EFFORT = val
                    send({"jsonrpc": "2.0", "id": mid, "result": offers()})
            elif MODELS:
                if val not in MODELS or val.startswith("broken/"):
                    send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "model not found"}})
                else:
                    CUR_MODEL = val
                    send({"jsonrpc": "2.0", "id": mid, "result": offers()})
            else:
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "unknown configId"}})
        elif method == "session/prompt":
            scenario = m["params"]["prompt"][0]["text"]
            if scenario == "full":
                run_full()
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            elif scenario in ("suggest", "withdraw"):
                text("agent_message_chunk", "Ready.")
                update({"sessionUpdate": "prompt_suggestions_update", "suggestions": [
                    {"prompt": [{"type": "resource_link", "uri": "file:///tmp/foo"}]},
                    {"prompt": [{"type": "text", "text": "Run "}, {"type": "text", "text": "the tests"}]},
                ]})
                clear = {"sessionUpdate": "prompt_suggestions_update", "suggestions": []}
                update(clear, sid="different")
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": SID, "_meta": {"isReplay": True}, "update": clear}})
                if scenario == "withdraw":
                    update(clear)
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            elif scenario == "autoperm":
                send({"jsonrpc": "2.0", "id": "perm-a", "method": "session/request_permission", "params": {
                    "sessionId": SID, "toolCall": {"toolCallId": "p1", "title": "Edit a.txt", "kind": "edit"},
                    "options": [{"optionId": "yes", "name": "Yes", "kind": "allow_once"},
                                {"optionId": "no", "name": "No", "kind": "reject_once"}]}})
                wait_for(lambda x: x.get("id") == "perm-a" and "method" not in x)
                text("agent_message_chunk", "Edited.")
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            elif scenario == "cancel":
                text("agent_message_chunk", "Working")
                wait_for(lambda x: x.get("method") == "session/cancel")
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "cancelled"}})
            else:
                text("agent_message_chunk", scenario)
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif mid is not None and method is not None:
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "Method not found"}})


main()
