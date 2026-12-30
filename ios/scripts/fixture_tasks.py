"""The made-up Mac's schedules and new projects, for fixture-gateway.py.

    /fixture/schedules {"case": "some"}   "none"; "elsewhere": a Mac in another
                   time zone; "asleep": it can't wake itself for a run
    /fixture/lose  {"times": 1}   the next changes to a schedule or a new
                   project happen, and the answer is lost
    /fixture/clone {"seconds": 4, "fail": "…"}   how long a clone takes, and
                   why it fails
"""

import re
import time

DAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]


def schedule(id, name, prompt, rule, when, **extra):
    return {"id": id, "name": name, "prompt": prompt, "model": "claude-opus-5-5", "agent": "Opus 5.5", "paused": False,
            "wakeMac": False, "rule": rule, "when": {"repeat": "daily", "days": 2, "minute": 540, "every": 2, "unit": "hours",
                                                    "day": tomorrow(), **when}, "runs": [], **extra}


def tomorrow():
    return time.strftime("%Y-%m-%d", time.localtime(time.time() + 86400))


def some():
    return [
        schedule("s-triage", "Morning PR triage", "Review open pull requests in this repository. Summarize what changed, and list the ones that need attention first.",
                 "Weekdays at 9:00", {"repeat": "weekdays"}, next="tomorrow at 9:00", nextAt=(time.time() + 40000) * 1000, last="Ran today at 9:00",
                 project="storefront", projectID="p_store", effort="high", agent="Opus 5.5 · High", arguments="--add-dir ../design",
                 check="gh pr list --json number | grep -q number", checkSeconds=15, wakeMac=True,
                 runs=[{"id": "r1", "state": "done", "seen": True, "at": "Today at 9:00", "words": "Finished in 4 min", "session": "s_receipts"},
                       {"id": "r2", "state": "failed", "seen": True, "at": "Yesterday at 9:00", "words": "Failed: the usage limit was reached", "session": "t-closed-deploy"},
                       {"id": "r3", "state": "skipped", "seen": True, "at": "Monday at 9:00", "words": "Skipped · check exited 1"}]),
        schedule("s-flaky", "CI flake check", "Inspect recent failed CI runs on main and fix any clear flakes.", "Every 2 hours", {"repeat": "interval"},
                 next="today at 16:00", nextAt=(time.time() + 3000) * 1000, last="Failed today at 14:00", failed=True, project="tidepool", projectID="p_tide",
                 runs=[{"id": "r4", "state": "failed", "seen": False, "at": "Today at 14:00", "words": "Failed: gh isn’t signed in", "session": "s_tide_ci"}]),
        schedule("s-office", "Watch the error log", "Look at new errors since the last run.", "Weekdays, every hour from 9:00 to 17:00", {"repeat": "keep"},
                 next="today at 17:00", nextAt=(time.time() + 6000) * 1000),
        schedule("s-deps", "Weekly dependency audit", "Audit dependencies for outdated versions and known security advisories.", "Mondays at 7:30",
                 {"repeat": "chosen", "minute": 450}, paused=True, last="Ran Monday at 7:30", project="storefront", projectID="p_store"),
        schedule("s-old", "Nightly backup", "Back up the notes folder.", "Every day at 2:00", {"minute": 120}, paused=True,
                 note="Still on in Diri 1.0", inDiri1=True),
    ]


def words(when):
    clock = f"{when.get('minute', 0) // 60}:{when.get('minute', 0) % 60:02d}"
    match when["repeat"]:
        case "once":
            return f"Once on {when['day']} at {clock}"
        case "interval":
            return f"Every {when['every']} {when['unit']}"
        case "weekdays":
            return f"Weekdays at {clock}"
        case "chosen":
            return ", ".join(d for i, d in enumerate(DAYS) if when["days"] >> i & 1) + f" at {clock}"
    return f"Every day at {clock}"


def store(f):
    return f.state.setdefault("tasks", {"schedules": some(), "case": "some", "lose": 0, "jobs": [], "clone": {"seconds": 4}})


def fixture(f, what, body):
    """False when `what` isn't one of these."""
    t = store(f)
    match what:
        case "schedules":
            t["case"] = body.get("case", "some")
            t["schedules"] = [] if t["case"] == "none" else some()
        case "lose":
            t["lose"] = int(body.get("times", 1))
        case "clone":
            t["clone"] = body
        case _:
            return False
    return True


def everything(t, session=None):
    here = -time.timezone if not time.localtime().tm_isdst else -time.altzone
    zone = {"offset": 32400, "later": 32400, "name": "Asia/Tokyo"} if t["case"] == "elsewhere" else {"offset": here, "name": time.tzname[0]}
    if t["case"] != "elsewhere":  # the other half of the year, as the phone works it out
        later = time.localtime(time.time() + 182 * 86400)
        zone["later"] = later.tm_gmtoff
    return {"now": int(time.time() * 1000), "today": time.strftime("%Y-%m-%d"), "zone": zone, "canWake": True, "wakeReady": t["case"] != "asleep",
            "schedules": t["schedules"], **({"session": session} if session else {})}


def route(handler, method, parts, body):
    """None when the path isn't one of these."""
    f = handler.fixture
    t = store(f)
    match parts:
        case ["api", "schedules", *rest]:
            answer = schedules(f, t, method, rest, body)
        case ["api", "projects", "new", *rest]:
            answer = projects(f, t, method, rest, body)
        case _:
            return None
    if method == "POST" and t["lose"] and not isinstance(answer, tuple):
        t["lose"] -= 1

        def hang_up():
            handler.close_connection = True
            handler.connection.close()
        return hang_up
    return answer


def schedules(f, t, method, rest, body):
    if not rest:
        if method == "POST" and not any(s["id"] == body["id"] for s in t["schedules"]):
            if not body.get("prompt"):
                return {"error": "Write a prompt first."}, 400
            t["schedules"].append(edit(f, schedule(body["id"], body["prompt"][:40], "", "", {}), body))
        return everything(t)
    s = next((s for s in t["schedules"] if s["id"] == rest[0]), None)
    if s is None:
        return everything(t) if rest[1:] == ["delete"] else ({"error": "that schedule isn't on your Mac any more"}, 404)
    match rest[1:]:
        case []:
            if body.get("when", {}).get("repeat") == "chosen" and not body["when"]["days"]:
                return {"error": "Choose at least one day."}, 400
            edit(f, s, body)
        case ["set"]:
            if body.get("paused") is False and s.get("inDiri1") and not body.get("both"):
                return {"error": "Diri 1.0 still runs this schedule", "code": "diri1"}, 409
            s["paused"] = body.get("paused", s["paused"])
            s["wakeMac"] = body.get("wakeMac", s["wakeMac"])
            if s["paused"]:
                s.pop("next", None)
            else:
                s.update(next="tomorrow at 9:00", nextAt=(time.time() + 50000) * 1000)
                s.pop("note", None)
                s.pop("inDiri1", None)
        case ["run"]:
            if not any(r["id"] == body["run"] for r in s["runs"]):
                if s.get("working"):
                    return {"error": "the previous run is still working"}, 409
                s["runs"].insert(0, {"id": body["run"], "state": "running", "seen": True, "at": "Now", "words": "Working", "session": "s_search"})
                s["working"] = True
            return everything(t, "s_search")
        case ["seen"]:
            for r in s["runs"]:
                if r["id"] == body["run"]:
                    r["seen"] = True
        case ["delete"]:
            t["schedules"].remove(s)
        case _:
            return {"error": "no such endpoint"}, 404
    return everything(t)


def edit(f, s, body):
    for key in ("prompt", "model", "effort"):
        if key in body:
            s[key] = body[key]
    if body.get("name"):
        s["name"] = body["name"]
    if "model" in body or "effort" in body:
        s["agent"] = s["model"]
    if "project" in body:
        project = next((p for p in f.state["projects"] if p["id"] == body["project"]), None)
        s.pop("project", None), s.pop("projectID", None)
        if project:
            s.update(project=project["name"], projectID=project["id"])
    if "when" in body:
        s["when"] = {**s["when"], **body["when"]}
        s["rule"] = words(s["when"])
        s.update(next="tomorrow at 9:00", nextAt=(time.time() + 50000) * 1000)
    return s


def projects(f, t, method, rest, body):
    for j in t["jobs"]:
        step(f, t, j)
    if method == "GET":
        return {"jobs": [shown(j) for j in reversed(t["jobs"])]}
    if rest[1:] == ["cancel"]:
        j = next((j for j in t["jobs"] if j["id"] == rest[0]), None)
        if j is None:
            return {"error": "your Mac isn't making that project"}, 404
        if j["state"] == "running":
            j["state"] = "cancelled"
        return shown(j)
    if rest:
        return {"error": "no such endpoint"}, 404
    for j in t["jobs"]:
        if j["id"] == body["id"]:
            return shown(j)
    url = body.get("url", "")
    if body["kind"] == "clone" and not re.match(r"https://[\w.-]+/|git@|ssh://|[\w.-]+/[\w.-]+$", url):
        return {"error": "Use an https or ssh address, or owner/name for GitHub."}, 400
    name = body.get("name") or re.split(r"[/:]", url.rstrip("/"))[-1].removesuffix(".git")
    path = body["parent"].rstrip("/") + "/" + name
    if any(p["root"] == path for p in f.state["projects"]):
        return {"error": f"There is already a “{name}” in that folder."}, 409
    j = {"id": body["id"], "kind": body["kind"], "name": name, "path": path, "state": "running", "from": time.time()}
    t["jobs"].append(j)
    step(f, t, j)
    return shown(j)


def shown(j):
    return {k: v for k, v in j.items() if k != "from"}


def step(f, t, j):
    if j["state"] != "running":
        return
    took = 0 if j["kind"] == "empty" else float(t["clone"].get("seconds", 4))
    part = 1 if took == 0 else (time.time() - j["from"]) / took
    if part < 1:
        j["step"] = ["Connecting", "Downloading", "Downloading", "Unpacking", "Writing files"][int(part * 5)]
        j.pop("percent", None)
        if j["step"] != "Connecting":
            j["percent"] = int(part * 100)
        return
    j.pop("step", None), j.pop("percent", None)
    if j["kind"] == "clone" and t["clone"].get("fail"):
        j.update(state="failed", error=t["clone"]["fail"])
        return
    j.update(state="done", projectID="p_" + j["name"])
    f.state["projects"].insert(0, {"id": "p_" + j["name"], "name": j["name"], "root": j["path"]})
