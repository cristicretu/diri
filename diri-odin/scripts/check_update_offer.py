#!/usr/bin/env python3
"""Whether a new Mac feed reaches every copy that is out, before it is published.

Sparkle offers a feed's highest build to copies with a lower one. A release that reuses a build
number, or whose number is below one that is already installed, is silently never offered there.
That includes copies of a release that was taken back: they are in withdrawn.xml, not in the feed.

usage: check_update_offer.py <new feed> --version X.Y.Z [--withdrawn FILE]
       check_update_offer.py --known X.Y.Z <published feed>   X.Y.Z is in the feed or withdrawn.xml
       check_update_offer.py --self-test
"""

import argparse
import os
import sys
import xml.etree.ElementTree as ET

S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
WITHDRAWN = os.path.join(os.path.dirname(os.path.abspath(__file__)), "withdrawn.xml")


def rows(text):
    """[(build, version, builds it has a small update from)]"""
    found = []
    for item in ET.fromstring(text).iter("item"):
        small = {int(e.get(S + "deltaFrom")) for e in item.iterfind(f"{S}deltas/enclosure")}
        found.append((int(item.findtext(S + "version")), item.findtext(S + "shortVersionString"), small))
    return found


def offer(feed, withdrawn, version):
    """(problems, lines that say who is offered what)"""
    new = [r for r in feed if r[1] == version]
    if len(new) != 1:
        return [f"the feed has {len(new)} entries for {version}"], []
    build, _, small = new[0]
    problems, lines = [], []
    gone = {r[0] for r in withdrawn}
    others = {r[0]: r[1] for r in feed + withdrawn if r[1] != version}
    for old, name in sorted(others.items(), reverse=True):
        note = ", taken back" if old in gone else ""
        if old >= build:
            problems.append(f"copies of {name} (build {old}{note}) would never be offered {version}: its build is {build}")
        else:
            lines.append(f"{name}{note}: {'small update' if old in small else 'whole download'}")
    for old, name, _ in feed:
        if old in gone and name != version:
            problems.append(f"{name} was taken back, and the feed has it again")
    return problems, lines


def self_test():
    feed = [(201, "2.0.3", {200, 199}), (199, "2.0.1", set())]
    back = [(200, "2.0.2", set())]
    cases = [
        ("everyone is offered it", feed, back, "2.0.3", 0),
        ("the same build as one taken back", [(200, "2.0.3", set()), (199, "2.0.1", set())], back, "2.0.3", 1),
        ("a build below one taken back", [(198, "2.0.3", set())], back, "2.0.3", 1),
        ("the same build as the last release", [(199, "2.0.3", set()), (199, "2.0.1", set())], [], "2.0.3", 1),
        ("one taken back is in the feed again", feed + [(200, "2.0.2", set())], back, "2.0.3", 1),
        ("the new version is missing", feed, back, "2.0.4", 1),
    ]
    failed = 0
    for title, new, old, version, expected in cases:
        problems, _ = offer(new, old, version)
        ok = len(problems) == expected
        failed += not ok
        print(("ok    " if ok else "FAIL  ") + title + ("" if ok else f": {problems}"))
    lines = offer(feed, back, "2.0.3")[1]
    ok = lines == ["2.0.2, taken back: small update", "2.0.1: small update"]
    print(("ok    " if ok else "FAIL  ") + "says who gets what" + ("" if ok else f": {lines}"))
    rows(open(WITHDRAWN, encoding="utf-8").read())
    return 1 if failed or not ok else 0


def main():
    parser = argparse.ArgumentParser(usage=__doc__)
    parser.add_argument("feed", nargs="?")
    parser.add_argument("--version")
    parser.add_argument("--known")
    parser.add_argument("--withdrawn", default=WITHDRAWN)
    parser.add_argument("--self-test", action="store_true")
    options = parser.parse_args()
    if options.self_test:
        return self_test()
    feed = rows(open(options.feed, encoding="utf-8").read())
    withdrawn = rows(open(options.withdrawn, encoding="utf-8").read())
    if options.known:
        return 0 if options.known in {r[1] for r in feed + withdrawn} else 1
    problems, lines = offer(feed, withdrawn, options.version)
    for line in lines:
        print(f"  {options.version} is offered to {line}")
    for problem in problems:
        print(f"error: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
