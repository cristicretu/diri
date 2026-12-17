#!/usr/bin/env python3
# A fake `agy acp` (Antigravity CLI 1.5.26) for gemini_acp_tests.odin. Message shapes are copied
# from the real agy talking to a fake Gemini API: MCP calls go through `call_mcp_tool` with
# {ServerName, ToolName, Arguments}, kind "execute", title "MCP Tool <name>", and a permission
# request offers {allow: allow_once, deny: reject_once}. A denied call ends as a failed
# tool_call_update whose rawOutput says "permission check failed ...", and the turn ends with no
# text, as agy does.
# argv and every received line are appended to $AGY_FAKE_LOG. With --dangerously-skip-permissions
# nothing asks. session/load accepts any id (agy loads the ids `agy -p` wrote) and replays one turn.
# Like agy, the session has computer use only if session/new|load named it in "mcpServers" (agy
# answers those only once the servers listed their tools); without it the turn just says so.
import json
import os
import sys

LOG = os.environ.get("AGY_FAKE_LOG", "/dev/null")
SKIP = "--dangerously-skip-permissions" in sys.argv


def log(line):
    with open(LOG, "a") as f:
        f.write(line.rstrip("\n") + "\n")


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def update(sid, upd):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": upd}})


log("ARGV " + json.dumps(sys.argv[1:]))
pending = None  # (prompt id, sid, tool id)
servers = {}  # sid -> MCP server names from session/new|load
CALL = {"Arguments": {"app": "Safari"}, "ServerName": "diri-computer-use", "ToolName": "open_app"}


def tool(sid, tid, status, extra=None):
    u = {"sessionUpdate": "tool_call" if status == "in_progress" and extra is None else "tool_call_update",
         "toolCallId": tid, "name": "call_mcp_tool", "args": CALL, "status": status, "kind": "execute",
         "title": "MCP Tool open_app", "rawInput": CALL}
    if extra:
        u.update(extra)
    update(sid, u)


for line in sys.stdin:
    log(line)
    try:
        m = json.loads(line)
    except Exception:
        continue
    meth, mid = m.get("method"), m.get("id")
    p = m.get("params", {})
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentInfo": {"version": "1.5.30"}, "agentCapabilities": {"loadSession": True}}})
    elif meth == "session/new":
        servers["agy-new-1"] = [s.get("name") for s in p.get("mcpServers", [])]
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "agy-new-1"}})
    elif meth == "session/load":
        sid = p["sessionId"]
        servers[sid] = [s.get("name") for s in p.get("mcpServers", [])]
        update(sid, {"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": "earlier"}})
        update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "OLD REPLY"}})
        # agy 1.5.31 lists its models here, and leaves the key out when it can't reach Google.
        models = {"models": {"currentModelId": "other", "availableModels": [{"modelId": "other", "name": "Other"}]}}
        send({"jsonrpc": "2.0", "id": mid, "result": models if sid == "refused-listed" else {}})
    elif meth == "session/set_model" and p["sessionId"].startswith("refused-"):
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "Unknown model ID: " + p["modelId"]}})
    elif meth in ("session/set_model", "session/set_mode"):
        send({"jsonrpc": "2.0", "id": mid, "result": {}})
    elif meth == "session/prompt":
        sid = p["sessionId"]
        if sid.startswith("404-"):
            text = p["prompt"][0]["text"]
            if text == "continue" and sid in ("404-recover", "404-text"):
                reply = "Finished."
            else:
                if sid == "404-text":
                    update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Checking."}})
                elif sid != "404-early":
                    tool(sid, "read", "in_progress")
                    tool(sid, "read", "completed", {"rawOutput": "ok"})
                reply = "\n\u26a0 NOT_FOUND (code 404): Requested entity was not found.\n"
                if sid == "404-text":
                    reply = "agent executor error: generating and executing: Error 404, Message: Requested entity was not found., Status: NOT_FOUND, Details: []"
            update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": reply}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "cancelled" if sid == "404-cancel" else "end_turn"}})
            continue
        tid = "tc-1"
        if "diri-computer-use" not in servers.get(sid, []):
            update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "No tools loaded."}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            continue
        tool(sid, tid, "in_progress")
        if SKIP:
            tool(sid, tid, "completed", {"rawOutput": "opened"})
            update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Opened Safari."}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            continue
        tool(sid, tid, "pending", {})
        req = {"sessionUpdate": "tool_call", "toolCallId": tid, "name": "call_mcp_tool", "args": CALL,
               "status": "pending", "kind": "execute", "title": "MCP Tool open_app", "rawInput": CALL}
        send({"jsonrpc": "2.0", "method": "session/request_permission", "id": "1",
              "params": {"sessionId": sid, "toolCall": req,
                         "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                                     {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}})
        pending = (mid, sid, tid)
    elif meth is None and mid == "1" and pending:
        pmid, sid, tid = pending
        pending = None
        outcome = m.get("result", {}).get("outcome", {})
        if outcome.get("optionId") == "allow":
            tool(sid, tid, "completed", {"rawOutput": "opened"})
            update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Opened Safari."}})
        else:
            tool(sid, tid, "failed", {"rawOutput": "permission check failed for mcp \"diri-computer-use/open_app\": user denied permission for mcp(diri-computer-use/open_app)"})
        send({"jsonrpc": "2.0", "id": pmid, "result": {"stopReason": "end_turn"}})
    elif meth == "session/cancel":
        pass
    elif mid is not None and meth:
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "nf"}})
