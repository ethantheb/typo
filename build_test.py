#!/usr/bin/env python3
"""Tests of build.py's own steps, run by build.py --test. They build and run
no program: stand-ins write what one would."""

import contextlib
import io
import subprocess
import sys
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
import build  # noqa: E402

SUMMARY = "134 phases in 3m 02.4s. The full log: perf.log\n"
CUT     = "[65/134] narrow Git and diff panes\n            ok    the divider is held\n"


class In_A_Folder(unittest.TestCase):
    def setUp(self):
        held = tempfile.TemporaryDirectory()
        self.addCleanup(held.cleanup)
        self.dir = Path(held.name)


class Perf_Suite(In_A_Folder):
    def suite(self, text, code):
        """Whether run_perf passes a suite that logs `text` (None: makes no log)
        and exits with `code`, and what it wrote."""
        log = self.dir / "perf.log"

        def stand_in(cmd, **kwargs):
            if text is not None:
                log.write_text(text, encoding="utf-8")
            return subprocess.CompletedProcess(cmd, code)

        console = self.dir / "console.txt"
        with mock.patch.object(build.subprocess, "run", stand_in), open(console, "wb") as out:
            passed = build.run_perf("typo-perf", {"TYPO_PERF_LOG": str(log)}, stdout=out)
        return passed, console.read_text(encoding="utf-8")

    def test_whole_suite_passes(self):
        self.assertEqual(self.suite(CUT + SUMMARY, 0), (True, ""))

    def test_failed_suite_fails(self):
        self.assertFalse(self.suite(CUT + SUMMARY, 1)[0])

    def test_suite_cut_short_fails(self):
        passed, said = self.suite(CUT, 0)
        self.assertFalse(passed)
        self.assertIn("ended before its summary", said)
        self.assertIn("the divider is held", said)

    def test_suite_without_a_log_fails(self):
        self.assertFalse(self.suite(None, 0)[0])
        self.assertFalse(self.suite("", 0)[0])

    def test_an_earlier_runs_summary_does_not_count(self):
        (self.dir / "perf.log").write_text(SUMMARY)
        self.assertFalse(self.suite(None, 0)[0])

    def test_summary_is_what_the_suite_writes(self):
        source = (build.ROOT / "src/perf_report.odin").read_text(encoding="utf-8")
        self.assertIn('"%d phases in %dm %04.1fs."', source)
        self.assertIn('add_line(fmt.tprintf("%s The full log: %s", took', source)


class Perf_Beside(In_A_Folder):
    def test_an_earlier_runs_output_is_not_shown(self):
        console = self.dir / "perf-quick.txt"
        console.write_text("an earlier run's\n")
        looked = threading.Event()

        def stand_in(exe, fake, perf_build):
            looked.wait(10)  # the builds go on while the output is first looked at
            console.write_text("this run's\n")
            return True

        with (
            mock.patch.object(build, "TEST_OUT", self.dir),
            mock.patch.object(build, "perf_beside", stand_in),
            mock.patch.object(build.time, "sleep", lambda secs: looked.set()),
            contextlib.redirect_stdout(io.StringIO()) as shown,
            ThreadPoolExecutor(1) as pool,
        ):
            passed, _ = build.show_perf_beside(build.start_perf_beside(pool, "", None, None))
        self.assertTrue(passed)
        self.assertEqual(shown.getvalue().split(), ["this", "run's"])


class Testless_Package(In_A_Folder):
    def outcome(self, said, checks):
        """Whether a package passes whose test run fails saying `said`, and which
        `odin check` passes or not."""
        def stand_in(cmd, stdout, **kwargs):
            stdout.write(said.encode())
            return subprocess.CompletedProcess(cmd, 1)

        with (
            mock.patch.object(build, "TEST_OUT", self.dir),
            mock.patch.object(build.subprocess, "run", stand_in),
            mock.patch.object(build, "run_captured", return_value=(checks, "")),
        ):
            return build.test_package("src/trash", None, None)[1]

    def test_passes_if_it_compiles(self):
        said = f"Cannot test package; {build.NO_TESTS}.\n"
        self.assertTrue(self.outcome(said, checks=True))
        self.assertFalse(self.outcome(said, checks=False))

    def test_other_failures_fail(self):
        self.assertFalse(self.outcome("1 test failed.", checks=True))


class Linked_Locally(In_A_Folder):
    def setUp(self):
        super().setUp()
        self.linked = self.dir / "linked" / "typo.exe"
        self.exe    = self.dir / "build" / "typo.exe"
        for folder in (self.linked.parent, self.exe.parent):
            folder.mkdir()
        self.linked.write_text("new")
        self.linked.with_suffix(".pdb").write_text("new pdb")
        self.exe.write_text("old")

    def files(self):
        return sorted(p.name for p in self.exe.parent.iterdir())

    def test_copied(self):
        self.assertEqual(build.copy_linked(self.linked, self.exe, True), ("", False))
        self.assertEqual(self.exe.read_text(), "new")
        self.assertEqual(self.files(), ["typo.exe", "typo.pdb"])

    def test_one_that_is_gone_leaves_the_old(self):
        self.linked.unlink()
        problem, again = build.copy_linked(self.linked, self.exe, False)
        self.assertIn("still the old one", problem)
        self.assertFalse(again)
        self.assertEqual(self.exe.read_text(), "old")

    @unittest.skipUnless(build.IS_WINDOWS, "a program in use can be replaced elsewhere")
    def test_one_in_use_fails_the_build(self):
        before = self.exe.stat().st_mtime_ns
        cmd = ["odin", "build", "src", f"-out:{self.exe}"]
        with (
            mock.patch.object(build, "OUT", self.exe.parent),
            mock.patch.object(build, "LINK_OUT", self.linked.parent),
            mock.patch.object(build, "run_captured", return_value=(True, "")) as odin,
            mock.patch.object(build.time, "sleep"),
            open(self.exe),
        ):
            built, said = build.odin_build(cmd)

        # Linked once, to the other folder; the copy was what was tried again
        self.assertFalse(built)
        self.assertIn(f"{self.exe} is still the old one", said)
        odin.assert_called_once()
        self.assertIn(f"-out:{self.linked}", odin.call_args.args[0])
        self.assertEqual(self.exe.stat().st_mtime_ns, before)
        self.assertEqual(self.files(), ["typo.exe"])


if __name__ == "__main__":
    unittest.main()
