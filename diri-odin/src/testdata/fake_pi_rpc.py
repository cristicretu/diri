#!/usr/bin/env python3
"""Minimal fake `pi --mode rpc` server for Pi chat driver tests."""

import json
import os
import sys
import time

LOG_PATH = os.environ.get("PI_FAKE_LOG", "")
SESS_DIR = os.environ.get("PI_FAKE_SESS_DIR", "")
MODE = os.environ.get("PI_FAKE_MODE", "normal")

argv = sys.argv[1:]
resumed_session = ""
for i, a in enumerate(argv):
    if a == "--session" and i + 1 < len(argv):
        resumed_session = argv[i + 1]

session_id = "pi-sess-001"
session_file = resumed_session if resumed_session else ""
cur_provider = "anthropic"
cur_model_id = "claude-sonnet-4-5"
cur_thinking = "medium"
is_streaming = False


def log_rec(obj):
    if not LOG_PATH:
        return
    with open(LOG_PATH, "a", encoding="utf-8") as f:
        f.write(json.dumps(obj) + "\n")


def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


log_rec({"argv": argv, "resumed_session": resumed_session})

MODELS = [
    {
        "provider": "anthropic",
        "id": "claude-sonnet-4-5",
        "name": "Claude Sonnet 4.5",
        "reasoning": True,
        "contextWindow": 200000,
    },
    {
        "provider": "openrouter",
        "id": "anthropic/claude-opus-4-6",
        "name": "Claude Opus 4.6 (OpenRouter)",
        "reasoning": True,
        "contextWindow": 200000,
    },
    {
        "provider": "openai",
        "id": "gpt-5.3-codex",
        "name": "GPT-5.3 Codex",
        "reasoning": True,
        "contextWindow": 400000,
    },
]

COMMANDS = [
    {"name": "review", "description": "Review current git diff", "source": "prompt"},
    {"name": "deploy", "description": "Deploy staging build", "source": "skill"},
]

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        cmd = json.loads(line)
    except Exception as exc:
        emit({"type": "response", "command": "parse", "success": False, "error": str(exc)})
        continue
    log_rec(cmd)
    rid = cmd.get("id", "")
    ctype = cmd.get("type", "")

    if ctype == "get_state":
        emit({
            "id": rid,
            "type": "response",
            "command": "get_state",
            "success": True,
            "data": {
                "model": {
                    "provider": cur_provider,
                    "id": cur_model_id,
                    "contextWindow": 200000,
                },
                "thinkingLevel": cur_thinking,
                "isStreaming": is_streaming,
                "isCompacting": False,
                "steeringMode": "all",
                "followUpMode": "one-at-a-time",
                "sessionFile": session_file,
                "sessionId": session_id,
                "autoCompactionEnabled": True,
                "messageCount": 2 if session_file else 0,
                "pendingMessageCount": 0,
            },
        })

    elif ctype == "get_available_models":
        emit({
            "id": rid,
            "type": "response",
            "command": "get_available_models",
            "success": True,
            "data": {"models": MODELS},
        })

    elif ctype == "get_available_thinking_levels":
        emit({
            "id": rid,
            "type": "response",
            "command": "get_available_thinking_levels",
            "success": True,
            "data": {"levels": ["off", "minimal", "low", "medium", "high", "xhigh"]},
        })

    elif ctype == "get_commands":
        emit({
            "id": rid,
            "type": "response",
            "command": "get_commands",
            "success": True,
            "data": {"commands": COMMANDS},
        })

    elif ctype == "set_model":
        cur_provider = cmd.get("provider", cur_provider)
        cur_model_id = cmd.get("modelId", cur_model_id)
        emit({
            "id": rid,
            "type": "response",
            "command": "set_model",
            "success": True,
            "data": {
                "provider": cur_provider,
                "id": cur_model_id,
                "contextWindow": 200000,
            },
        })

    elif ctype == "set_thinking_level":
        cur_thinking = cmd.get("level", cur_thinking)
        emit({
            "id": rid,
            "type": "response",
            "command": "set_thinking_level",
            "success": True,
        })

    elif ctype == "compact":
        emit({"type": "compaction_start", "reason": "manual"})
        emit({
            "type": "compaction_end",
            "reason": "manual",
            "result": {"tokensBefore": 48000, "estimatedTokensAfter": 1200},
            "aborted": False,
        })
        emit({
            "id": rid,
            "type": "response",
            "command": "compact",
            "success": True,
            "data": {"summary": "Compacted"},
        })

    elif ctype == "clear_queue":
        emit({
            "id": rid,
            "type": "response",
            "command": "clear_queue",
            "success": True,
            "data": {"steering": [], "followUp": []},
        })

    elif ctype == "abort":
        is_streaming = False
        emit({"id": rid, "type": "response", "command": "abort", "success": True})
        emit({
            "type": "message_end",
            "message": {"role": "assistant", "stopReason": "aborted", "content": []},
        })
        emit({"type": "agent_settled"})

    elif ctype == "extension_ui_response":
        log_rec({"ui_reply": cmd})

    elif ctype == "prompt":
        msg = cmd.get("message", "")
        emit({
            "id": rid,
            "type": "response",
            "command": "prompt",
            "success": True,
            "data": {"disposition": "started"},
        })
        if MODE == "error":
            emit({"type": "agent_start"})
            emit({
                "type": "message_end",
                "message": {
                    "role": "assistant",
                    "stopReason": "error",
                    "errorMessage": "API key invalid",
                    "content": [],
                },
            })
            emit({"type": "agent_settled"})
            continue

        # Materialize session file lazily on first assistant turn, matching real Pi.
        if not session_file and SESS_DIR:
            session_file = os.path.join(SESS_DIR, f"{session_id}.jsonl")
            with open(session_file, "w", encoding="utf-8") as sf:
                sf.write(json.dumps({"type": "session", "id": session_id}) + "\n")

        emit({"type": "agent_start"})
        emit({"type": "message_start", "message": {"role": "user", "content": msg}})
        emit({"type": "message_start", "message": {"role": "assistant", "content": []}})

        if MODE == "ui_dialog":
            # Verify driver cancels modal extension UI request instead of deadlocking.
            emit({
                "type": "extension_ui_request",
                "id": "ui-1",
                "method": "confirm",
                "title": "Confirm deploy",
                "message": "Proceed?",
            })
            reply_line = sys.stdin.readline().strip()
            if reply_line:
                log_rec({"ui_received": json.loads(reply_line)})

        emit({
            "type": "message_update",
            "assistantMessageEvent": {"type": "thinking_delta", "contentIndex": 0, "delta": "Inspecting main.odin"},
        })
        emit({
            "type": "tool_execution_start",
            "toolCallId": "tc-1",
            "toolName": "edit",
            "args": {
                "path": "src/main.odin",
                "oldText": "old_val := 1\n",
                "newText": "new_val := 2\n",
            },
        })
        emit({
            "type": "tool_execution_end",
            "toolCallId": "tc-1",
            "toolName": "edit",
            "isError": False,
            "result": {"content": [{"type": "text", "text": "Updated src/main.odin"}]},
        })
        reply = f"Resumed reply ({cur_provider}/{cur_model_id}, {cur_thinking}): {msg}" if resumed_session else f"Pi reply ({cur_provider}/{cur_model_id}, {cur_thinking}): {msg}"
        mid = len(reply) // 2
        emit({
            "type": "message_update",
            "assistantMessageEvent": {"type": "text_delta", "contentIndex": 1, "delta": reply[:mid]},
        })
        emit({
            "type": "message_update",
            "assistantMessageEvent": {"type": "text_delta", "contentIndex": 1, "delta": reply[mid:]},
        })
        emit({
            "type": "message_end",
            "message": {
                "role": "assistant",
                "stopReason": "stop",
                "content": [{"type": "text", "text": reply}],
                "usage": {"input": 1500, "cacheRead": 500, "cacheWrite": 0, "output": 320},
            },
        })
        emit({"type": "agent_end"})
        emit({"type": "agent_settled"})
