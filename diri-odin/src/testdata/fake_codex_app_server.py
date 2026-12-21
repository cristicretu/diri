#!/usr/bin/env python3
# A fake `codex app-server` for codex_server_tests.odin. Speaks the app-server JSON-RPC (protocol
# v2, as codex-cli 0.172 does: no "jsonrpc" field, one message per line) on stdio. Every line it
# receives is appended to $CODEX_FAKE_LOG. The prompt text picks the scenario:
#   full       reasoning summary, streamed text, a command, a file change and a computer-use MCP
#              call that each wait for an approval, a plan, token usage, rate limits, malformed
#              lines and a request Diri does not serve, then "Done."
#   deny       one command approval; after a decline, waits for the note (turn/steer)
#   interrupt  streams "Working", waits for turn/interrupt, ends the turn "interrupted"
#   limit      the usage-limit error, then a failed turn
#   ask        asks with request_user_input_async (questions on the agentMessage item)
#   ask2       the same with two questions in one call
#   guardian   Auto's reviewer (codex-cli 0.172 shapes) blocks `rm -rf build`; the turn ends. Then
#              thread/approveGuardianDeniedAction is answered {} and the retry message
#              ("Approved. Try it again.") gets the command reviewed, approved and run.
#   guardian_steer  a reviewed network call is approved (no item of its own), then the command
#              is blocked and the turn waits for the approval and the retry steer, then runs it
#   anything else  replies with that text
# skills/list offers one skill, "tidy"; a turn that carries a skill item replies "+skill:<name>".
# thread/resume knows "thr-1" (a thread it started) and "exec-0001" (an old `codex exec` session);
# any other id is refused, like a thread whose rollout is gone.
import json
import os
import sys

LOG = os.environ.get("CODEX_FAKE_LOG", "/dev/null")
KNOWN = {"thr-1", "exec-0001"}
state = {"thread": None, "turn": 0, "req": 0}


def log(line):
    with open(LOG, "a") as f:
        f.write(line.rstrip("\n") + "\n")


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def raw(text):
    sys.stdout.write(text + "\n")
    sys.stdout.flush()


def note(method, **params):
    params.setdefault("threadId", state["thread"])
    send({"method": method, "params": params})


def read():
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    log(line)
    return json.loads(line)


def request(method, params):
    rid = state["req"]
    state["req"] += 1
    send({"id": rid, "method": method, "params": params})
    while True:
        m = read()
        if m.get("id") == rid and "method" not in m:
            return m
        handle(m)


def turn_id():
    return "turn-%d" % state["turn"]


def item(kind, it, status=None):
    it = dict(it)
    if status:
        it["status"] = status
    note("item/" + kind, turnId=turn_id(), item=it)


def delta(item_id, text):
    note("item/agentMessage/delta", turnId=turn_id(), itemId=item_id, delta=text)


def message(item_id, text):
    item("started", {"type": "agentMessage", "id": item_id, "text": ""})
    delta(item_id, text)
    item("completed", {"type": "agentMessage", "id": item_id, "text": text})


def complete(status="completed", error=None):
    turn = {"id": turn_id(), "items": [], "status": status, "durationMs": 4200}
    if error:
        turn["error"] = error
    note("turn/completed", turn=turn)


def run_full():
    note("item/reasoning/summaryTextDelta", turnId=turn_id(), itemId="r1", summaryIndex=0, delta="**Checking** the ")
    note("item/reasoning/summaryTextDelta", turnId=turn_id(), itemId="r1", summaryIndex=0, delta="tests first")
    item("completed", {"type": "reasoning", "id": "r1", "summary": []})
    message("m1", "Looking.")
    raw("not json at all")
    raw('{"broken": ')
    cmd = {"type": "commandExecution", "id": "c1", "command": "/bin/zsh -lc 'npm test'", "commandActions": [], "cwd": "/tmp"}
    item("started", cmd, "inProgress")
    r = request("item/commandExecution/requestApproval", {"threadId": state["thread"], "turnId": turn_id(), "itemId": "c1", "startedAtMs": 1, "command": "/bin/zsh -lc 'npm test'", "cwd": "/tmp", "reason": "Runs the test suite"})
    log("ANSWER command " + json.dumps(r.get("result")))
    item("completed", dict(cmd, exitCode=1), "failed")
    fc = {"type": "fileChange", "id": "f1", "changes": [{"path": "/tmp/proj/src/main.rs", "kind": {"type": "update"}, "diff": "@@\n-old\n+new\n+more\n"}]}
    item("started", fc, "inProgress")
    r = request("item/fileChange/requestApproval", {"threadId": state["thread"], "turnId": turn_id(), "itemId": "f1", "startedAtMs": 2})
    log("ANSWER file " + json.dumps(r.get("result")))
    item("completed", fc, "completed")
    r = request("mcpServer/elicitation/request", {
        "threadId": state["thread"], "turnId": turn_id(), "serverName": "diri_computer_use", "mode": "form",
        "message": 'Allow the diri_computer_use MCP server to run tool "click"?',
        "requestedSchema": {"type": "object", "properties": {}},
        "_meta": {"codex_approval_kind": "mcp_tool_call", "persist": ["session", "always"], "tool_name": "click", "tool_params": {"app": "Safari", "x": 10}},
    })
    log("ANSWER mcp " + json.dumps(r.get("result")))
    mcp = {"type": "mcpToolCall", "id": "t1", "server": "diri_computer_use", "tool": "click", "arguments": {"app": "Safari"}}
    item("started", mcp, "inProgress")
    item("completed", mcp, "completed")
    r = request("item/tool/call", {"threadId": state["thread"], "turnId": turn_id(), "callId": "x", "tool": "nope", "arguments": {}})
    log("ANSWER dynamic " + json.dumps(r))
    note("turn/plan/updated", turnId=turn_id(), plan=[{"step": "Read code", "status": "completed"}, {"step": "Fix the bug", "status": "inProgress"}, {"step": "Test", "status": "pending"}])
    note("thread/tokenUsage/updated", turnId=turn_id(), tokenUsage={
        "last": {"totalTokens": 5300, "inputTokens": 5000, "cachedInputTokens": 0, "outputTokens": 300, "reasoningOutputTokens": 0},
        "total": {"totalTokens": 9000, "inputTokens": 8000, "cachedInputTokens": 0, "outputTokens": 1000, "reasoningOutputTokens": 0},
        "modelContextWindow": 258000})
    send({"method": "account/rateLimits/updated", "params": {"rateLimits": {"limitId": "codex", "primary": {"usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1800000000}}}})
    note("item/agentMessage/delta", threadId="other-thread", turnId="t-x", itemId="zz", delta="NOT MINE")
    message("m2", "Done.")
    complete()


def run_deny():
    cmd = {"type": "commandExecution", "id": "c9", "command": "rm -rf build", "commandActions": [], "cwd": "/tmp"}
    item("started", cmd, "inProgress")
    r = request("item/commandExecution/requestApproval", {"threadId": state["thread"], "turnId": turn_id(), "itemId": "c9", "startedAtMs": 1, "command": "rm -rf build"})
    log("ANSWER command " + json.dumps(r.get("result")))
    item("completed", cmd, "declined")
    while True:
        m = read()
        if m.get("method") == "turn/steer":
            send({"id": m["id"], "result": {"turnId": turn_id()}})
            break
        handle(m)
    message("m3", "OK, leaving build alone.")
    complete()


def run_interrupt():
    item("started", {"type": "agentMessage", "id": "m4", "text": ""})
    delta("m4", "Working")
    while True:
        m = read()
        if m.get("method") == "turn/interrupt":
            send({"id": m["id"], "result": {}})
            break
        handle(m)
    complete("interrupted")


def run_late_steer():
    item("started", {"type": "agentMessage", "id": "m5", "text": ""})
    delta("m5", "Pushing")
    while True:
        m = read()
        if m.get("method") == "turn/steer":
            # Turn completes right as the steer arrives, without echoing a userMessage item.
            send({"id": m["id"], "result": {"turnId": turn_id()}})
            break
        handle(m)
    delta("m5", " done.")
    item("completed", {"type": "agentMessage", "id": "m5", "text": "Pushing done."})
    complete()


def run_limit():
    err = {"message": "You've hit your usage limit. Upgrade to Pro or try again at 3:05 PM.", "codexErrorInfo": "usageLimitExceeded"}
    note("error", turnId=turn_id(), willRetry=False, error=err)
    complete("failed", err)


def run_ask():
    text = "Which would you pick for a short break?\n- Coffee\n- Tea\n- A walk"
    item("started", {"type": "agentMessage", "id": "call_q1", "text": ""})
    delta("call_q1", text)
    item("completed", {"type": "agentMessage", "id": "call_q1", "text": text, "delivery": "async",
                       "questions": [{"title": "Which would you pick for a short break?", "options": ["Coffee", "Tea", "A walk"]}]})
    complete()


def run_ask2():
    text = "Two quick questions."
    item("started", {"type": "agentMessage", "id": "call_q2", "text": ""})
    delta("call_q2", text)
    item("completed", {"type": "agentMessage", "id": "call_q2", "text": text, "delivery": "async",
                       "questions": [{"title": "Which database?", "options": ["Postgres", "SQLite"]},
                                     {"title": "Add a cache?", "options": ["Yes", "No"]}]})
    complete()


def review(rid, target, action, status, rationale=None, completed=False):
    params = {"turnId": turn_id(), "reviewId": rid, "targetItemId": target, "startedAtMs": 1, "action": action,
              "review": {"status": status, "riskLevel": "high" if status == "denied" else "low",
                         "userAuthorization": "low", "rationale": rationale}}
    if completed:
        params.update(completedAtMs=2, decisionSource="agent")
    note("item/autoApprovalReview/" + ("completed" if completed else "started"), **params)


RM = {"type": "command", "source": "unifiedExec", "command": "/bin/zsh -lc 'rm -rf build'", "cwd": "/tmp/proj"}


def block_rm():
    review("rv1", "c7", RM, "inProgress")
    review("rv1", "c7", RM, "denied", "Deletes the build folder, which the task did not ask for.", completed=True)
    item("completed", {"type": "commandExecution", "id": "c7", "command": RM["command"], "commandActions": [], "cwd": "/tmp/proj"}, "declined")


def run_rm():
    review("rv2", "c8", RM, "inProgress")
    review("rv2", "c8", RM, "approved", completed=True)
    cmd = {"type": "commandExecution", "id": "c8", "command": RM["command"], "commandActions": [], "cwd": "/tmp/proj"}
    item("started", cmd, "inProgress")
    item("completed", dict(cmd, exitCode=0), "completed")
    message("m7", "Removed build.")


def run_guardian():
    block_rm()
    note("guardianWarning", message="Auto-review blocked a command.")
    note("autoApprovalReview/strictReviewRequired", turnId=turn_id(), startedAtMs=1)
    message("m6", "Auto-review blocked rm -rf build.")
    complete()


def run_guardian_steer():
    net = {"type": "networkAccess", "target": "https://example.com/x", "host": "example.com", "protocol": "https", "port": 443}
    review("rn1", None, net, "inProgress")
    review("rn1", None, net, "approved", completed=True)
    block_rm()
    steered = False
    while not steered:
        m = read()
        if m.get("method") == "turn/steer":
            send({"id": m["id"], "result": {"turnId": turn_id()}})
            item("started", {"type": "userMessage", "id": "u1", "content": m["params"]["input"]})  # as Codex echoes a steer
            steered = True
        else:
            handle(m)
    run_rm()
    complete()


def run_turn(text):
    state["turn"] += 1
    note("turn/started", turn={"id": turn_id(), "items": [], "status": "inProgress"})
    if text == "full":
        run_full()
    elif text == "deny":
        run_deny()
    elif text == "interrupt":
        run_interrupt()
    elif text == "late_steer":
        run_late_steer()
    elif text == "limit":
        run_limit()
    elif text == "ask":
        run_ask()
    elif text == "ask2":
        run_ask2()
    elif text == "guardian":
        run_guardian()
    elif text == "guardian_steer":
        run_guardian_steer()
    elif text == "Approved. Try it again.":
        run_rm()
        complete()
    else:
        message("m0", "Got: " + text.splitlines()[-1])
        complete()


def thread_obj(tid):
    return {"thread": {"id": tid, "status": {"type": "idle"}, "turns": []}, "model": "gpt-test", "modelProvider": "openai", "cwd": "/tmp",
            "approvalPolicy": "on-request", "approvalsReviewer": "user", "sandbox": {"type": "readOnly"}}


def handle(m):
    method = m.get("method")
    mid = m.get("id")
    p = m.get("params") or {}
    if method == "initialize":
        send({"id": mid, "result": {"userAgent": "fake/0.172.0", "codexHome": "/tmp/fake", "platformFamily": "unix", "platformOs": "macos"}})
    elif method == "initialized":
        pass
    elif method == "thread/start":
        state["thread"] = "thr-1"
        send({"id": mid, "result": thread_obj("thr-1")})
        note("thread/started", thread={"id": "thr-1"})
    elif method == "thread/resume":
        tid = p.get("threadId")
        if tid in KNOWN:
            state["thread"] = tid
            send({"id": mid, "result": thread_obj(tid)})
        else:
            send({"id": mid, "error": {"code": -32600, "message": "no rollout found for thread id " + str(tid)}})
    elif method == "skills/list":
        cwd = (p.get("cwds") or ["/tmp"])[0]
        send({"id": mid, "result": {"data": [{"cwd": cwd, "errors": [], "skills": [
            {"name": "tidy", "description": "Tidy up imports", "path": cwd + "/.codex/skills/tidy/SKILL.md", "scope": "repo", "enabled": True},
            {"name": "pstack:poteto-mode", "description": "Stacked PR workflow", "path": cwd + "/.codex/plugins/cache/pstack-claude/pstack/1.0.0/skills/poteto-mode/SKILL.md", "scope": "user", "enabled": True, "pluginId": "pstack@pstack-claude"}]}]}})
    elif method == "thread/sample":
        assert p["threadId"] == state["thread"] and p["expectedTurnId"] == turn_id()
        assert p["effort"] == "low" and p["prompt"]
        send({"id": mid, "result": {"text": " Run the tests "}})
    elif method == "turn/start":
        text = p["input"][0]["text"]
        skills = [i["name"] for i in p["input"][1:] if i.get("type") == "skill"]
        send({"id": mid, "result": {"turn": {"id": "turn-%d" % (state["turn"] + 1), "items": [], "status": "inProgress"}}})
        run_turn(text + "".join(" +skill:" + n for n in skills))
    elif method == "thread/compact/start":
        # Recorded from codex-cli 0.172: an empty result, then the compaction runs as a turn.
        assert p == {"threadId": state["thread"]}, p
        send({"id": mid, "result": {}})
        state["turn"] += 1
        note("turn/started", turn={"id": turn_id(), "items": [], "status": "inProgress"})
        item("started", {"type": "contextCompaction", "id": "cc1", "startedAtMs": 1, "completedAtMs": None})
        item("completed", {"type": "contextCompaction", "id": "cc1", "startedAtMs": 1, "completedAtMs": 2})
        complete()
    elif method == "thread/approveGuardianDeniedAction":
        assert p["threadId"] == state["thread"] and p["event"]["id"] in ("rv1",), p
        send({"id": mid, "result": {}})
    elif mid is not None and method is not None:
        send({"id": mid, "error": {"code": -32601, "message": "unexpected " + method}})


while True:
    handle(read())
