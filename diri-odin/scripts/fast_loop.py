#!/usr/bin/env python3
"""Fast dev & agent feedback loop for Diri Odin.

Subcommands:
  check      Parallel `odin check` across host, linux_amd64, and windows_amd64 (~0.2s).
  affected   List `@(test)` procedures affected by git changes or explicit files.
  test       Typecheck first, reuse cached test binary when inputs match, and run
             only the affected (or matched) tests with HOME set to a scratch dir.
  list       List discovered `@(test)` procedures (optionally filtered by --match).

Examples:
  ./scripts/fast_loop.py check
  ./scripts/fast_loop.py affected
  ./scripts/fast_loop.py test
  ./scripts/fast_loop.py test --match acp
  ./scripts/fast_loop.py test --files src/daemon_handoff.odin --json
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import time
from typing import Iterable, Sequence

TEST_DEF_RE = re.compile(
    r"^@\(test\)\s*\n(?:@[^\n]*\n)*([A-Za-z_][A-Za-z0-9_]*)\s*::",
    re.MULTILINE,
)
TOP_DECL_RE = re.compile(
    r"^([A-Za-z_][A-Za-z0-9_]*)\s*::\s*(?:proc\b|struct\b|enum\b|union\b|bit_set\b|distinct\b|\#config\b)",
    re.MULTILINE,
)
PRIVATE_FILE_RE = re.compile(r'@\([^)]*private\s*=\s*"file"[^)]*\)')

MACOS_LINKER_FLAGS = (
    "-framework Cocoa -framework Metal -framework QuartzCore -framework CoreText "
    "-framework CoreGraphics -framework WebKit -framework Speech -framework AVFoundation "
    "-framework ImageIO -framework CoreMedia -framework CoreVideo -framework AVKit -lsqlite3"
)
LINUX_LINKER_FLAGS = (
    "-lX11 -lEGL -lGLESv2 -lfreetype -lharfbuzz -lfontconfig -lsqlite3 "
    "-lpthread -ldl -lm -Wl,--build-id -Wl,--gc-sections -Wl,--as-needed"
)

COMMON_STOP_STEMS = {"test", "tests", "src", "main", "odin", "darwin", "linux", "windows", "posix"}
GENERIC_SYMBOLS = {"main", "init", "destroy", "free", "reset", "clear", "update", "render", "draw", "tick"}


@dataclass
class CheckResult:
    target: str
    ok: bool
    elapsed_ms: int
    exit_code: int
    errors: list[str]
    warning_count: int


@dataclass
class AffectedPlan:
    changed_files: list[str]
    direct_tests: list[str]
    symbol_tests: list[str]
    tests: list[str]
    matched_symbols: list[str]


def repo_paths() -> tuple[Path, Path]:
    script_dir = Path(__file__).resolve().parent
    diri_odin_dir = script_dir.parent
    repo_root = diri_odin_dir.parent
    return repo_root, diri_odin_dir


def parse_tests_in_text(text: str) -> list[str]:
    return TEST_DEF_RE.findall(text)


def parse_exported_symbols(text: str) -> list[str]:
    """Return top-level non-file-private declarations suitable for reverse lookup."""
    lines = text.splitlines()
    symbols: list[str] = []
    seen: set[str] = set()
    for idx, line in enumerate(lines):
        m = TOP_DECL_RE.match(line)
        if not m:
            continue
        sym = m.group(1)
        if len(sym) < 5 or sym in GENERIC_SYMBOLS or sym.startswith("test_"):
            continue
        # Look back over immediate attribute lines above the declaration.
        j = idx - 1
        file_private = False
        while j >= 0 and lines[j].lstrip().startswith("@"):
            if PRIVATE_FILE_RE.search(lines[j]):
                file_private = True
                break
            j -= 1
        if file_private or sym in seen:
            continue
        seen.add(sym)
        symbols.append(sym)
    return symbols


def stem_tokens(path: Path) -> list[str]:
    parts = [p for p in path.stem.lower().split("_") if p and p not in COMMON_STOP_STEMS]
    return parts


def stem_matches(changed_file: Path, test_file: Path) -> bool:
    """True when test_file's filename closely corresponds to changed_file's subsystem."""
    c_stem = changed_file.stem.lower()
    t_stem = test_file.stem.lower()
    if c_stem == t_stem:
        return True
    # Strip trailing _tests / _test from test file to compare base stems.
    t_base = re.sub(r"_tests?$", "", t_stem)
    if t_base == c_stem:
        return True
    # e.g. acp_driver.odin -> acp_tests.odin (shared first token >= 3 chars when test base is that prefix)
    c_toks = stem_tokens(changed_file)
    t_toks = stem_tokens(Path(t_base + ".odin"))
    if not c_toks or not t_toks:
        return False
    if len(t_toks) == 1 and len(t_toks[0]) >= 3 and c_toks[0] == t_toks[0]:
        return True
    if len(c_toks) >= 2 and len(t_toks) >= 2 and c_toks[:2] == t_toks[:2]:
        return True
    if len(c_toks) == 1 and len(c_toks[0]) >= 4 and t_toks[0] == c_toks[0]:
        return True
    return False


def discover_all_tests(src_dir: Path) -> dict[str, list[str]]:
    """Map filename (relative to src_dir) -> list of @(test) names."""
    out: dict[str, list[str]] = {}
    for p in sorted(src_dir.glob("*.odin")):
        tests = parse_tests_in_text(p.read_text(encoding="utf-8", errors="replace"))
        if tests:
            out[p.name] = tests
    return out


def discover_affected_tests(
    src_dir: Path,
    changed_files: Sequence[Path],
    *,
    direct_only: bool = False,
) -> AffectedPlan:
    """Find tests affected by changed .odin files in src_dir."""
    odin_files = sorted(src_dir.glob("*.odin"))
    texts: dict[str, str] = {}
    tests_by_file: dict[str, list[str]] = {}
    for p in odin_files:
        txt = p.read_text(encoding="utf-8", errors="replace")
        texts[p.name] = txt
        tlist = parse_tests_in_text(txt)
        if tlist:
            tests_by_file[p.name] = tlist

    norm_changed: list[Path] = []
    seen_changed: set[str] = set()
    for cf in changed_files:
        name = cf.name
        if name in texts and name not in seen_changed:
            seen_changed.add(name)
            norm_changed.append(src_dir / name)

    direct_set: set[str] = set()
    direct_list: list[str] = []
    exported_syms: list[str] = []
    seen_syms: set[str] = set()

    for cf in norm_changed:
        # 1. Tests inside the changed file itself.
        for t in tests_by_file.get(cf.name, ()):
            if t not in direct_set:
                direct_set.add(t)
                direct_list.append(t)
        # 2. Stem-matched test files.
        for fname, tlist in tests_by_file.items():
            if fname == cf.name:
                continue
            if stem_matches(cf, Path(fname)):
                for t in tlist:
                    if t not in direct_set:
                        direct_set.add(t)
                        direct_list.append(t)
        # 3. Exported symbols for reverse lookup.
        for sym in parse_exported_symbols(texts[cf.name]):
            if sym not in seen_syms:
                seen_syms.add(sym)
                exported_syms.append(sym)

    symbol_set: set[str] = set()
    symbol_list: list[str] = []
    matched_syms: set[str] = set()

    if not direct_only and exported_syms:
        # Single compiled alternation regex per test file is very fast (~ms across 150 test files).
        sym_re = re.compile(r"\b(?:" + "|".join(re.escape(s) for s in exported_syms) + r")\b")
        for fname, tlist in tests_by_file.items():
            if fname in seen_changed:
                continue
            hits = sym_re.findall(texts[fname])
            if not hits:
                continue
            matched_syms.update(hits)
            for t in tlist:
                if t not in direct_set and t not in symbol_set:
                    symbol_set.add(t)
                    symbol_list.append(t)

    combined = direct_list + symbol_list
    return AffectedPlan(
        changed_files=[p.name for p in norm_changed],
        direct_tests=direct_list,
        symbol_tests=symbol_list,
        tests=combined,
        matched_symbols=sorted(matched_syms),
    )


def git_changed_odin_files(repo_root: Path, src_dir: Path, base: str | None) -> list[Path]:
    """Collect modified/staged/untracked src/*.odin files relative to base (or HEAD)."""
    changed: set[Path] = set()
    cmds: list[list[str]] = []
    if base:
        cmds.append(["git", "diff", "--name-only", f"{base}...HEAD"])
        cmds.append(["git", "diff", "--name-only"])
    else:
        cmds.append(["git", "diff", "--name-only", "HEAD"])
    cmds.append(["git", "ls-files", "--others", "--exclude-standard"])

    for cmd in cmds:
        proc = subprocess.run(cmd, cwd=repo_root, capture_output=True, text=True)
        if proc.returncode != 0:
            continue
        for raw in proc.stdout.splitlines():
            raw = raw.strip()
            if not raw:
                continue
            p = (repo_root / raw).resolve()
            if p.parent == src_dir.resolve() and p.suffix == ".odin" and p.exists():
                changed.add(p)
    return sorted(changed)


def run_odin_check_target(diri_odin_dir: Path, package: str, target: str) -> CheckResult:
    cmd = ["odin", "check", package, "-no-entry-point"]
    if target != "native":
        cmd.append(f"-target:{target}")
    t0 = time.monotonic()
    proc = subprocess.run(cmd, cwd=diri_odin_dir, capture_output=True, text=True)
    elapsed_ms = int((time.monotonic() - t0) * 1000)
    combined = (proc.stdout + "\n" + proc.stderr).splitlines()
    errors: list[str] = []
    warnings = 0
    for line in combined:
        if "Warning:" in line:
            warnings += 1
        elif "Error:" in line or "Syntax Error:" in line:
            errors.append(line.strip())
    if proc.returncode != 0 and not errors:
        errors = [l.strip() for l in combined if l.strip()][:20]
    return CheckResult(
        target=target,
        ok=proc.returncode == 0,
        elapsed_ms=elapsed_ms,
        exit_code=proc.returncode,
        errors=errors,
        warning_count=warnings,
    )


def run_parallel_checks(
    diri_odin_dir: Path,
    package: str = "src",
    targets: Sequence[str] = ("native", "linux_amd64", "windows_amd64"),
) -> list[CheckResult]:
    with ThreadPoolExecutor(max_workers=max(1, len(targets))) as pool:
        futs = [pool.submit(run_odin_check_target, diri_odin_dir, package, t) for t in targets]
        return [f.result() for f in futs]


def compute_build_stamp(src_dir: Path, native_lib: Path | None, extra_key: str) -> str:
    """Fast mtime+size stamp over all Odin sources, testdata, and native static archive."""
    h = hashlib.sha256()
    h.update(extra_key.encode("utf-8"))
    for p in sorted(src_dir.glob("*.odin")):
        st = p.stat()
        h.update(f"{p.name}:{st.st_mtime_ns}:{st.st_size}\n".encode("utf-8"))
    testdata = src_dir / "testdata"
    if testdata.is_dir():
        for p in sorted(testdata.rglob("*")):
            if p.is_file():
                st = p.stat()
                rel = p.relative_to(src_dir)
                h.update(f"{rel}:{st.st_mtime_ns}:{st.st_size}\n".encode("utf-8"))
    if native_lib and native_lib.exists():
        st = native_lib.stat()
        h.update(f"lib:{native_lib.name}:{st.st_mtime_ns}:{st.st_size}\n".encode("utf-8"))
    return h.hexdigest()


def host_test_build_config(diri_odin_dir: Path) -> tuple[Path, list[str]]:
    sysname = platform.system()
    if sysname == "Darwin":
        lib = diri_odin_dir / "src" / "platform_macos.a"
        flags = [
            "-build-mode:test",
            "-o:minimal",
            "-minimum-os-version:14.0",
            f"-extra-linker-flags:{MACOS_LINKER_FLAGS}",
        ]
        return lib, flags
    if sysname == "Linux":
        lib = diri_odin_dir / "src" / "platform_linux.a"
        flags = [
            "-build-mode:test",
            "-o:minimal",
            f"-extra-linker-flags:{LINUX_LINKER_FLAGS}",
        ]
        return lib, flags
    raise RuntimeError(f"Unsupported host OS for fast_loop test runner: {sysname}")


def ensure_test_binary(
    diri_odin_dir: Path,
    *,
    rebuild: bool = False,
) -> tuple[Path, bool, int, str]:
    """Return (binary_path, cache_hit, build_ms, error_output)."""
    src_dir = diri_odin_dir / "src"
    build_dir = diri_odin_dir / "build"
    build_dir.mkdir(parents=True, exist_ok=True)
    bin_path = build_dir / "dev-tests"
    stamp_path = build_dir / "dev-tests.stamp"

    native_lib, flags = host_test_build_config(diri_odin_dir)
    if not native_lib.exists():
        hint = "./build.sh" if platform.system() == "Darwin" else "./build_linux.sh"
        return (
            bin_path,
            False,
            0,
            f"missing {native_lib.relative_to(diri_odin_dir)}; run `{hint}` once from diri-odin/ to compile the native bridge archive.",
        )

    stamp = compute_build_stamp(src_dir, native_lib, " ".join(flags))
    if not rebuild and bin_path.exists() and stamp_path.exists():
        if stamp_path.read_text(encoding="utf-8").strip() == stamp:
            return bin_path, True, 0, ""

    cmd = ["odin", "build", "src", *flags, f"-out:{bin_path}"]
    t0 = time.monotonic()
    proc = subprocess.run(cmd, cwd=diri_odin_dir, capture_output=True, text=True)
    build_ms = int((time.monotonic() - t0) * 1000)
    if proc.returncode != 0:
        return bin_path, False, build_ms, (proc.stdout + "\n" + proc.stderr).strip()

    stamp_path.write_text(stamp + "\n", encoding="utf-8")
    return bin_path, False, build_ms, ""


def run_selected_tests(
    diri_odin_dir: Path,
    bin_path: Path,
    tests: Sequence[str],
    *,
    run_all: bool = False,
    timeout_sec: int = 120,
) -> tuple[bool, int, int, str]:
    """Execute the compiled Odin test binary with HOME isolated to a scratch dir."""
    cmd = [str(bin_path)]
    if not run_all:
        cmd.append("-tests:" + ",".join(tests))
    t0 = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="diri-fast-loop-home-") as fake_home:
        env = os.environ.copy()
        env["HOME"] = fake_home
        try:
            proc = subprocess.run(
                cmd,
                cwd=diri_odin_dir,
                env=env,
                capture_output=True,
                text=True,
                timeout=timeout_sec,
            )
            elapsed_ms = int((time.monotonic() - t0) * 1000)
            output = (proc.stdout + "\n" + proc.stderr).strip()
            return proc.returncode == 0, proc.returncode, elapsed_ms, output
        except subprocess.TimeoutExpired as exc:
            elapsed_ms = int((time.monotonic() - t0) * 1000)
            out = (exc.stdout or "") if isinstance(exc.stdout, str) else ""
            err = (exc.stderr or "") if isinstance(exc.stderr, str) else ""
            return False, 124, elapsed_ms, f"Timed out after {timeout_sec}s\n{out}\n{err}".strip()


def filter_tests_by_pattern(all_tests: Iterable[str], pattern: str) -> list[str]:
    rx = re.compile(pattern, re.IGNORECASE)
    return [t for t in all_tests if rx.search(t)]


def cmd_check(args: argparse.Namespace, diri_odin_dir: Path) -> int:
    targets = [t.strip() for t in args.targets.split(",") if t.strip()]
    results = run_parallel_checks(diri_odin_dir, package=args.package, targets=targets)
    ok = all(r.ok for r in results)
    if args.json:
        print(json.dumps({"ok": ok, "package": args.package, "results": [asdict(r) for r in results]}, indent=2))
    else:
        for r in results:
            status = "PASS" if r.ok else "FAIL"
            print(f"[{status}] odin check {args.package} ({r.target}): {r.elapsed_ms} ms ({r.warning_count} warnings)")
            for err in r.errors:
                print(f"  {err}")
    return 0 if ok else 1


def resolve_plan(args: argparse.Namespace, repo_root: Path, src_dir: Path) -> AffectedPlan:
    if args.files:
        changed = []
        for raw in args.files:
            p = Path(raw)
            if not p.is_absolute():
                # Accept either `src/foo.odin`, `diri-odin/src/foo.odin`, or `foo.odin`.
                cands = [src_dir / raw, src_dir.parent / raw, repo_root / raw]
                p = next((c for c in cands if c.exists()), src_dir / p.name)
            changed.append(p)
    else:
        changed = git_changed_odin_files(repo_root, src_dir, args.base)
    return discover_affected_tests(src_dir, changed, direct_only=args.direct_only)


def cmd_affected(args: argparse.Namespace, repo_root: Path, src_dir: Path) -> int:
    plan = resolve_plan(args, repo_root, src_dir)
    if args.json:
        print(json.dumps(asdict(plan), indent=2))
        return 0
    if not plan.changed_files:
        print("No changed src/*.odin files.")
        return 0
    print(f"Changed files ({len(plan.changed_files)}): {', '.join(plan.changed_files)}")
    print(f"Affected tests ({len(plan.tests)}: {len(plan.direct_tests)} direct, {len(plan.symbol_tests)} symbol):")
    for t in plan.tests:
        tag = "direct" if t in set(plan.direct_tests) else "symbol"
        print(f"  [{tag}] {t}")
    return 0


def cmd_list(args: argparse.Namespace, src_dir: Path) -> int:
    by_file = discover_all_tests(src_dir)
    names = [t for tlist in by_file.values() for t in tlist]
    if args.match:
        names = filter_tests_by_pattern(names, args.match)
    if args.json:
        print(json.dumps({"count": len(names), "tests": names}, indent=2))
    else:
        for n in names:
            print(n)
    return 0


def cmd_test(args: argparse.Namespace, repo_root: Path, diri_odin_dir: Path) -> int:
    src_dir = diri_odin_dir / "src"
    check_results: list[CheckResult] = []
    if not args.no_check:
        targets = [t.strip() for t in args.targets.split(",") if t.strip()]
        check_results = run_parallel_checks(diri_odin_dir, package="src", targets=targets)
        if not all(r.ok for r in check_results):
            if args.json:
                print(json.dumps({"ok": False, "stage": "check", "checks": [asdict(r) for r in check_results]}, indent=2))
            else:
                for r in check_results:
                    if not r.ok:
                        print(f"[FAIL] odin check ({r.target}): {r.elapsed_ms} ms")
                        for e in r.errors:
                            print(f"  {e}")
            return 1

    tests: list[str] = []
    plan: AffectedPlan | None = None
    run_all = bool(args.all)

    if args.tests:
        tests = [t.strip() for t in args.tests.split(",") if t.strip()]
    elif args.match:
        by_file = discover_all_tests(src_dir)
        all_names = [t for tlist in by_file.values() for t in tlist]
        tests = filter_tests_by_pattern(all_names, args.match)
    elif not run_all:
        plan = resolve_plan(args, repo_root, src_dir)
        tests = plan.tests

    if not run_all and not tests:
        if args.json:
            print(json.dumps({
                "ok": True,
                "stage": "select",
                "checks": [asdict(r) for r in check_results],
                "selected": 0,
                "message": "No matching or affected tests.",
            }, indent=2))
        else:
            for r in check_results:
                print(f"[PASS] odin check ({r.target}): {r.elapsed_ms} ms")
            print("No matching or affected tests to run.")
        return 0

    if args.limit and not run_all and len(tests) > args.limit:
        tests = tests[: args.limit]

    bin_path, cache_hit, build_ms, build_err = ensure_test_binary(diri_odin_dir, rebuild=args.rebuild)
    if build_err:
        if args.json:
            print(json.dumps({"ok": False, "stage": "build", "error": build_err}, indent=2))
        else:
            print(f"[FAIL] test binary build:\n{build_err}", file=sys.stderr)
        return 1

    ok, exit_code, run_ms, output = run_selected_tests(
        diri_odin_dir,
        bin_path,
        tests,
        run_all=run_all,
        timeout_sec=args.timeout,
    )

    if args.json:
        payload = {
            "ok": ok,
            "stage": "test",
            "checks": [asdict(r) for r in check_results],
            "cache_hit": cache_hit,
            "build_ms": build_ms,
            "run_ms": run_ms,
            "exit_code": exit_code,
            "run_all": run_all,
            "tests": tests,
            "output": output,
        }
        if plan is not None:
            payload["affected"] = asdict(plan)
        print(json.dumps(payload, indent=2))
    else:
        for r in check_results:
            print(f"[PASS] odin check ({r.target}): {r.elapsed_ms} ms")
        build_note = "cache hit" if cache_hit else f"built in {build_ms} ms"
        scope = "all tests" if run_all else f"{len(tests)} test(s)"
        status = "PASS" if ok else "FAIL"
        print(f"[{status}] {scope} ({build_note}, ran in {run_ms} ms)")
        if output and (not ok or args.verbose):
            print(output)
        elif output:
            # Print the concise final summary line(s) from Odin's test runner.
            summary = [l for l in output.splitlines() if "tests" in l.lower() or "successful" in l.lower() or "failed" in l.lower()]
            for line in summary[-3:]:
                print(f"  {line}")
    return 0 if ok else 1


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Fast check and affected-test loop for Diri Odin.")
    sub = p.add_subparsers(dest="cmd")

    p_chk = sub.add_parser("check", help="Run parallel odin check across platforms.")
    p_chk.add_argument("--package", default="src", help="Package directory under diri-odin/ (default: src)")
    p_chk.add_argument("--targets", default="native,linux_amd64,windows_amd64", help="Comma-separated check targets")
    p_chk.add_argument("--json", action="store_true", help="Emit JSON output")

    p_aff = sub.add_parser("affected", help="Show tests affected by git changes or --files.")
    p_aff.add_argument("--base", default=None, help="Git base ref for diff (default: working tree vs HEAD)")
    p_aff.add_argument("--files", nargs="*", default=None, help="Explicit changed .odin files")
    p_aff.add_argument("--direct-only", action="store_true", help="Skip symbol reverse-lookup; only direct/stem matches")
    p_aff.add_argument("--json", action="store_true", help="Emit JSON output")

    p_list = sub.add_parser("list", help="List discovered @(test) names.")
    p_list.add_argument("--match", default=None, help="Case-insensitive regex filter")
    p_list.add_argument("--json", action="store_true", help="Emit JSON output")

    p_test = sub.add_parser("test", help="Typecheck, build/reuse cached test binary, and run selected tests.")
    p_test.add_argument("--base", default=None, help="Git base ref for affected-test discovery")
    p_test.add_argument("--files", nargs="*", default=None, help="Explicit changed .odin files for affected discovery")
    p_test.add_argument("--tests", default=None, help="Comma-separated exact test names")
    p_test.add_argument("--match", default=None, help="Case-insensitive regex filter on test names")
    p_test.add_argument("--all", action="store_true", help="Run the full test suite")
    p_test.add_argument("--direct-only", action="store_true", help="Skip symbol reverse-lookup")
    p_test.add_argument("--limit", type=int, default=0, help="Cap number of selected tests (0 = unlimited)")
    p_test.add_argument("--targets", default="native,linux_amd64,windows_amd64", help="Pre-build check targets")
    p_test.add_argument("--no-check", action="store_true", help="Skip parallel odin check before running tests")
    p_test.add_argument("--rebuild", action="store_true", help="Ignore cached test binary and rebuild")
    p_test.add_argument("--timeout", type=int, default=120, help="Test execution timeout in seconds")
    p_test.add_argument("-v", "--verbose", action="store_true", help="Print full Odin test runner output on pass")
    p_test.add_argument("--json", action="store_true", help="Emit JSON output")

    return p


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if not args.cmd:
        args = parser.parse_args(["check"])

    repo_root, diri_odin_dir = repo_paths()
    src_dir = diri_odin_dir / "src"

    if args.cmd == "check":
        return cmd_check(args, diri_odin_dir)
    if args.cmd == "affected":
        return cmd_affected(args, repo_root, src_dir)
    if args.cmd == "list":
        return cmd_list(args, src_dir)
    if args.cmd == "test":
        return cmd_test(args, repo_root, diri_odin_dir)
    parser.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
