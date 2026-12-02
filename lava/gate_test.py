#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Tests of lava/gate.py: a local web server instead of the download server. Run: python3 lava/gate_test.py"""
import contextlib
import functools
import http.server
import io
import json
import tempfile
import threading
import tomllib
import unittest
from pathlib import Path

import gate

DATE = "2026-11-28-0100"
NAME = "meta-agl/qemux86-64/agl-image-minimal"
ROW = {"repo": "meta-agl", "machine": "qemux86-64", "target": "agl-image-minimal"}


class Quiet(http.server.SimpleHTTPRequestHandler):
    """A web server handler that records the requested paths instead of printing them."""

    seen = []

    def log_message(self, *args):
        """Remember the request."""
        self.seen.append(self.path)


class Case(unittest.TestCase):
    """One download server per test."""

    def setUp(self):
        """A temporary folder served by a local web server, with the place of one result file."""
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        Quiet.seen = []
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=self.tmp.name))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_port}"
        self.result_file = self.root / "nightly" / DATE / NAME / "lava-report" / "result.toml"
        self.result_file.parent.mkdir(parents=True)

    def run_gate(self, level, outcome=None, rows=(ROW,), minutes="0", message="", key="gate_nightly"):
        """Run the gate once with this level in this key of boards.toml (None: key absent) and, if given, this result.

        Returns (status, output)."""
        boards = self.root / "boards.toml"
        line = "" if level is None else f'{key} = "{level}"\n'
        boards.write_text('[[image]]\nrepo = "meta-agl"\nmachine = "qemux86-64"\ntarget = "agl-image-minimal"\n'
                          f'arrive_minutes = 1\njob_minutes = 1\n{line}')
        if outcome is not None:
            self.result_file.write_text(f'outcome = "{outcome}"\nmessage = {json.dumps(message)}\njob_url = "https://lab/1"\n')
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = gate.main(["--url", self.url, "--date", DATE, "--matrix", json.dumps({"include": list(rows)}),
                            "--boards", str(boards), "--interval", "0.05", "--max-minutes", minutes])
        return rc, out.getvalue()

    def test_report_is_the_default_and_asks_nothing(self):
        """Without a gate nothing is requested and the run stays green."""
        for level in (None, "report"):
            self.assertEqual(self.run_gate(level, "fail")[0], 0)
        self.assertEqual(Quiet.seen, [])

    def test_levels(self):
        """Which outcome turns the run red at which level."""
        table = {"pass": (0, 0), "fail": (1, 1), "incomplete": (1, 1), "not-arrived": (0, 1), "error": (0, 1),
                 "nonsense": (0, 1)}
        for outcome, (tests, strict) in table.items():
            with self.subTest(outcome=outcome):
                self.assertEqual(self.run_gate("tests", outcome)[0], tests)
                self.assertEqual(self.run_gate("strict", outcome)[0], strict)

    def test_no_result_in_time(self):
        """A missing result warns at "tests" and is red at "strict"."""
        self.assertEqual(self.run_gate("tests")[0], 0)
        rc, out = self.run_gate("strict")
        self.assertEqual(rc, 1)
        self.assertIn("no result", out)

    def test_waits_for_a_result_that_comes_later(self):
        """The gate asks again until the result is there."""
        timer = threading.Timer(0.3, lambda: self.result_file.write_text('outcome = "pass"\n'))
        timer.start()
        self.addCleanup(timer.cancel)
        rc, out = self.run_gate("strict", minutes="1")
        self.assertEqual(rc, 0, out)

    def test_an_image_the_run_did_not_build_is_not_waited_for(self):
        """Only images of this run are judged."""
        self.assertEqual(self.run_gate("strict", rows=[{**ROW, "target": "other"}])[0], 0)
        self.assertEqual(Quiet.seen, [])

    def test_a_text_of_the_file_cannot_start_a_line(self):
        """A text of the file cannot inject a workflow command into the job log."""
        out = self.run_gate("tests", "fail", message="x\n::error::injected")[1]
        self.assertNotIn("\n::", "\n" + out)

    def test_a_wrong_level_is_refused(self):
        """A mistake in boards.toml is not silently "report", in either key."""
        self.assertEqual(self.run_gate("red")[0], 2)
        self.assertEqual(self.run_gate("red", key="gate_pr")[0], 2)

    def test_the_level_for_pull_requests_does_not_change_a_nightly(self):
        """gate_pr is its own switch: set to strict, it asks for nothing and turns no nightly red."""
        self.assertEqual(self.run_gate("strict", "fail", key="gate_pr")[0], 0)
        self.assertEqual(Quiet.seen, [])

    def test_the_boards_file_of_the_kit_is_report_only(self):
        """The shipped list turns nothing red, for nightlies and for pull requests; raising the bar is a deliberate change."""
        boards = tomllib.loads((Path(gate.__file__).parent / "boards.toml").read_text())["image"]
        for key in gate.KEYS:
            self.assertEqual({b.get(key, "report") for b in boards}, {"report"}, key)


if __name__ == "__main__":
    unittest.main(verbosity=2)
