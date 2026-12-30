#!/usr/bin/env python3
"""A stand-in for GitHub's `gh`, for tests: a JSON file is the whole of GitHub.

usage: fake_gh.py STATE.json GH-ARGUMENTS...

STATE: {"signed_in": bool, "viewer": login, "origin": bare repository (a branch's commit is read
there), "repo": {gh repo view's fields}, "prs": [{gh pr view's fields, "threads": [...]}],
"fail": {"pr create": "before" | "after"}, "log": [every command]}. "after" does the work and then
loses the connection, once.
"""

import fcntl
import json
import os
import subprocess
import sys

path, args = sys.argv[1], sys.argv[2:]
lock = open(path + ".lock", "w")
fcntl.flock(lock, fcntl.LOCK_EX)
S = json.load(open(path))
S.setdefault("log", []).append(args)


def save():
    with open(path + ".new", "w") as f:
        json.dump(S, f)
    os.replace(path + ".new", path)


def die(msg, code=1):
    save()
    sys.stderr.write(msg + "\n")
    sys.exit(code)


def opt(name, default=""):
    return args[args.index(name) + 1] if name in args else default


def git(*a):
    r = subprocess.run(["git", *a], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else ""


def head_of(pr):
    return git("--git-dir", S.get("origin", ""), "rev-parse", "--verify", "--quiet", "refs/heads/" + pr["headRefName"]) or pr.get("headRefOid", "")


def show(pr):
    o = {k: v for k, v in pr.items() if k != "threads"}
    o["headRefOid"] = head_of(pr)
    want = opt("--json").split(",")
    print(json.dumps({k: o.get(k) for k in want if k in o}))


cmd = " ".join(args[:2])
if args[:2] == ["api", "graphql"]:
    q = json.load(sys.stdin)
    cmd = "graphql " + ("reply" if "addPullRequestReviewThreadReply" in q["query"] else "unresolve" if "unresolveReviewThread" in q["query"] else "resolve" if "resolveReviewThread" in q["query"] else "threads")
    S["log"][-1] = [cmd]
if not S.get("signed_in", True):
    die("To get started with GitHub CLI, please run:  gh auth login\nAlternatively, populate the GH_TOKEN environment variable with a GitHub API authentication token.", 4)
fail = S.get("fail", {}).pop(cmd, "")
LOST = "error connecting to api.github.com\ncheck your internet connection or https://githubstatus.com"
if fail == "before":
    die(LOST)


def finish(text=""):
    if fail == "after":
        die(LOST)
    save()
    if text:
        print(text)
    sys.exit(0)


def find(url):
    for p in S.get("prs", []):
        if p["url"] == url:
            return p
    die("GraphQL: Could not resolve to a PullRequest (repository.pullRequest)")


if cmd == "api user":
    finish(S["viewer"])
if cmd == "repo view":
    finish(json.dumps(S["repo"]))
if cmd == "pr view":
    if not args[2].startswith("--"):
        pr = find(args[2])
    else:
        branch = git("rev-parse", "--abbrev-ref", "HEAD")
        pr = next((p for p in reversed(S.get("prs", [])) if p["headRefName"] == branch), None)
        if not pr:
            die('no pull requests found for branch "%s"' % branch)
    save()
    show(pr)
    sys.exit(0)
if cmd == "pr create":
    branch = git("rev-parse", "--abbrev-ref", "HEAD")
    for p in S.setdefault("prs", []):
        if p["headRefName"] == branch and p["state"] == "OPEN":
            die('a pull request for branch "%s" into branch "main" already exists:\n%s' % (branch, p["url"]))
    n = max([p["number"] for p in S["prs"]] + [41]) + 1
    url = "https://github.com/acme/harbor/pull/%d" % n
    S["prs"].append({"number": n, "url": url, "title": opt("--title"), "body": opt("--body"), "state": "OPEN", "isDraft": False, "author": {"login": S["viewer"]},
                     "headRefName": branch, "baseRefName": "main", "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "reviewDecision": "",
                     "statusCheckRollup": [], "latestReviews": [], "reviews": [], "additions": 1, "deletions": 0, "changedFiles": 1, "threads": []})
    finish(url)
if cmd == "pr review":
    pr = find(args[2])
    r = {"author": {"login": S["viewer"]}, "state": "APPROVED" if "--approve" in args else "CHANGES_REQUESTED", "body": opt("--body"), "submittedAt": "2026-12-30T10:00:00Z"}
    pr["reviews"].append(r)
    pr["latestReviews"] = [x for x in pr["latestReviews"] if x["author"]["login"] != S["viewer"]] + [r]
    pr["reviewDecision"] = r["state"]
    finish()
if cmd == "pr merge":
    pr = find(args[2])
    if opt("--match-head-commit") != head_of(pr):
        die("GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)")
    if not S.get("queue"):
        pr["state"] = "MERGED"
    finish()
if cmd == "graphql threads":
    v = q["variables"]
    pr = next(p for p in S["prs"] if p["number"] == v["number"])
    page = {"hasNextPage": False, "endCursor": None}
    nodes = []
    for t in pr.get("threads", []):
        n = {"isResolved": False, "isOutdated": False, "startLine": None, "originalLine": t.get("line"), "originalStartLine": None, "diffSide": "RIGHT", "startDiffSide": None}
        n.update({k: x for k, x in t.items() if k not in ("comments", "hunk")})
        n["hunk"] = {"nodes": [{"diffHunk": t.get("hunk", "")}]}
        n["comments"] = {"pageInfo": page, "nodes": t["comments"]}
        nodes.append(n)
    finish(json.dumps({"data": {"repository": {"pullRequest": {"reviewThreads": {"pageInfo": page, "nodes": nodes}}}}}))
if cmd.startswith("graphql"):
    v = q["variables"]
    th = next((t for p in S["prs"] for t in p.get("threads", []) if t["id"] == v["threadId"]), None)
    if th is None:
        finish(json.dumps({"data": None, "errors": [{"message": "Could not resolve to a node with the global id of '%s'" % v["threadId"]}]}))
    if cmd == "graphql reply":
        c = {"id": "c-%d" % len(S["log"]), "url": "", "body": v["body"], "createdAt": "2026-12-30T10:00:00Z", "author": {"login": S["viewer"]}, "viewerDidAuthor": True, "replyTo": None}
        th["comments"].append(c)
        finish(json.dumps({"data": {"addPullRequestReviewThreadReply": {"comment": c}}}))
    th["isResolved"] = cmd == "graphql resolve"
    finish(json.dumps({"data": {("resolveReviewThread" if th["isResolved"] else "unresolveReviewThread"): {"thread": {"id": th["id"], "isResolved": th["isResolved"]}}}}))
die("fake gh doesn't know: %s" % " ".join(args))
