#!/usr/bin/env python3
"""Unit tests for diri-odin/scripts/fast_loop.py (no Odin toolchain required)."""

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fast_loop


class FastLoopDiscoveryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="diri-fast-loop-test-")
        self.src = Path(self.tmp.name) / "src"
        self.src.mkdir()

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def write(self, name: str, content: str) -> Path:
        p = self.src / name
        p.write_text(content, encoding="utf-8")
        return p

    def test_parse_tests_handles_stacked_attributes(self) -> None:
        txt = """
package diri

@(test)
test_plain :: proc(t: ^testing.T) {}

@(test)
@(private = "file")
test_stacked :: proc(t: ^testing.T) {}

not_a_test :: proc() {}
"""
        self.assertEqual(fast_loop.parse_tests_in_text(txt), ["test_plain", "test_stacked"])

    def test_parse_exported_symbols_skips_file_private_and_short(self) -> None:
        txt = """
package diri

@(private = "file")
internal_helper :: proc() {}

acp_job_tick :: proc() {}

Acp_Run :: struct {}

foo :: proc() {}

test_something :: proc() {}
"""
        self.assertEqual(fast_loop.parse_exported_symbols(txt), ["acp_job_tick", "Acp_Run"])

    def test_affected_discovery_combines_direct_stem_and_symbol_hits(self) -> None:
        driver = self.write(
            "acp_driver.odin",
            """
package diri

@(private = "file")
acp_internal_only :: proc() {}

acp_job_cancel :: proc() {}

@(test)
test_acp_inline :: proc(t: ^testing.T) {}
""",
        )
        self.write(
            "acp_tests.odin",
            """
package diri

@(test)
test_acp_stem_match :: proc(t: ^testing.T) {}
""",
        )
        self.write(
            "approvals_tests.odin",
            """
package diri

@(test)
test_approvals_calls_acp :: proc(t: ^testing.T) {
    acp_job_cancel()
}
""",
        )
        self.write(
            "unrelated_tests.odin",
            """
package diri

@(test)
test_unrelated :: proc(t: ^testing.T) {
    acp_internal_only()
}
""",
        )

        plan = fast_loop.discover_affected_tests(self.src, [driver])
        self.assertEqual(plan.changed_files, ["acp_driver.odin"])
        self.assertEqual(plan.direct_tests, ["test_acp_inline", "test_acp_stem_match"])
        self.assertEqual(plan.symbol_tests, ["test_approvals_calls_acp"])
        self.assertEqual(plan.tests, ["test_acp_inline", "test_acp_stem_match", "test_approvals_calls_acp"])
        self.assertEqual(plan.matched_symbols, ["acp_job_cancel"])

        direct_only = fast_loop.discover_affected_tests(self.src, [driver], direct_only=True)
        self.assertEqual(direct_only.tests, ["test_acp_inline", "test_acp_stem_match"])
        self.assertEqual(direct_only.symbol_tests, [])

    def test_stem_matching_precision(self) -> None:
        self.assertTrue(fast_loop.stem_matches(Path("daemon_handoff.odin"), Path("daemon_handoff_tests.odin")))
        self.assertTrue(fast_loop.stem_matches(Path("acp_driver.odin"), Path("acp_tests.odin")))
        self.assertTrue(fast_loop.stem_matches(Path("remote_conn.odin"), Path("remote_tests.odin")))
        self.assertFalse(fast_loop.stem_matches(Path("acp_driver.odin"), Path("canvas_tests.odin")))

    def test_build_stamp_changes_on_source_or_testdata_edit(self) -> None:
        f = self.write("a.odin", "package diri\n")
        td = self.src / "testdata"
        td.mkdir()
        fixture = td / "sample.txt"
        fixture.write_text("v1", encoding="utf-8")
        lib = self.src / "platform_macos.a"
        lib.write_bytes(b"archive1")

        s1 = fast_loop.compute_build_stamp(self.src, lib, "flags")
        s2 = fast_loop.compute_build_stamp(self.src, lib, "flags")
        self.assertEqual(s1, s2)

        fixture.write_text("v2-longer", encoding="utf-8")
        s3 = fast_loop.compute_build_stamp(self.src, lib, "flags")
        self.assertNotEqual(s1, s3)

        f.write_text("package diri\n// changed\n", encoding="utf-8")
        s4 = fast_loop.compute_build_stamp(self.src, lib, "flags")
        self.assertNotEqual(s3, s4)

    def test_filter_tests_by_pattern(self) -> None:
        names = ["test_acp_full", "test_remote_backoff", "test_ACP_cancel"]
        self.assertEqual(fast_loop.filter_tests_by_pattern(names, "acp"), ["test_acp_full", "test_ACP_cancel"])


if __name__ == "__main__":
    unittest.main()
