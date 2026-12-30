"""The made-up Mac's spaces, for fixture-gateway.py. None until asked for.

    /fixture/spaces {"case": "some"}   Personal, Work and Client, the last two
                    with looks of their own; "six" is as many as fit;
                    "none" takes them away
"""

import json
import pathlib
import uuid

LOOKS = json.loads((pathlib.Path(__file__).parent / "fixture-looks.json").read_text())
MOST = 6


def some():
    return [
        {"id": "5e1f0001", "name": "Personal", "color": "gray", "projects": []},
        {"id": "5e1f0002", "name": "Work", "color": "blue", "icon": "briefcase", "look": "theme:nord", "projects": ["p_store"]},
        {"id": "5e1f0003", "name": "Client", "color": "orange", "look": "skin:linen-06", "projects": ["p_tide"]},
    ]


def six():
    names = [("Side projects", "purple"), ("Research", "teal"), ("Home", "pink")]
    return some() + [{"id": f"5e1f000{at}", "name": name, "color": color, "projects": []} for at, (name, color) in enumerate(names, 4)]


def listed(state):
    """As in the list of sessions: a space with a look of its own has its colours too."""
    looks = {look["id"]: look for look in LOOKS}
    return [{**space, **{key: looks[space["look"]][key] for key in ("light", "dark") if key in looks.get(space.get("look"), {})}}
            for space in state.get("spaces", [])]


def route(handler, method, parts, body):
    state = handler.fixture.state
    if parts != ["api", "spaces"]:
        return None
    if method == "GET":
        return {"looks": LOOKS}
    spaces, projects = state.setdefault("spaces", []), [p["id"] for p in state["projects"]]
    at = next((i for i, space in enumerate(spaces) if space["id"] == body.get("id")), None)
    project = body.get("project")
    if body.get("do") != "new" and at is None:
        return {"error": "That space isn’t on your Mac any more."}, 409
    match body.get("do"):
        case "edit":
            for key in ("name", "color", "icon", "look"):
                if body.get(key):
                    spaces[at][key] = body[key]
                elif key in body and key in ("icon", "look"):
                    spaces[at].pop(key, None)
        case "place":
            spaces.insert(body["to"], spaces.pop(at))
        case "merge":
            gone = spaces.pop(at)
            spaces[max(at - 1, 0)]["projects"] += gone["projects"]
        case "move" | "new" if project in projects:
            if body["do"] == "new":
                if len(spaces) >= MOST:
                    return {"error": "There is no room for another space."}, 409
                if not spaces:
                    spaces.append({"id": uuid.uuid4().hex[:8], "name": "Personal", "color": "gray", "projects": []})
                name = next(p["name"] for p in state["projects"] if p["id"] == project)
                spaces.append({"id": uuid.uuid4().hex[:8], "name": name[0].upper() + name[1:], "color": "green", "projects": []})
                at = len(spaces) - 1
            for space in spaces:
                space["projects"] = [p for p in space["projects"] if p != project]
            spaces[at]["projects"].append(project)
        case _:
            return {"error": "missing project"}, 400
    made = spaces[at]["id"] if at < len(spaces) else body.get("id")
    if len(spaces) < 2:
        spaces.clear()
    handler.fixture.publish("sidebar", {})
    return {"ok": True, "id": made}


def fixture(f, name, body):
    if name != "spaces":
        return False
    with f.lock:
        f.state["spaces"] = {"some": some, "six": six}.get(body.get("case", "some"), list)()
    f.publish("sidebar", {})
    return True
