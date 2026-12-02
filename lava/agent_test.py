#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Tests of lava/agent.py. Usage: python3 lava/agent_test.py

Nothing outside this machine is contacted. Every test gets its own temporary folder with
  nightly/      a builder's nightly area with one image and its empty result folder
  server/       what the download server serves; empty until a test calls arrive()
  releng/       a fake create-jobs.py that prints its arguments, or fails on request
  lavacli       a fake that records each call and answers from state.json
  lab.toml, boards.toml
A test runs rounds of the agent and looks at the files it left, as a person would on a builder.

With LAVACLI_REAL=<path to lavacli> one more test runs the real tool against a local server that refuses the login, and checks
that its message does not show the token.
"""
import contextlib
import fcntl
import hashlib
import http.server
import io
import json
import os
import shutil
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent  # noqa: E402

# TOKEN is made up. BOARD is a boards.toml with one image and short names.
TOKEN = "S3cr3tT0ken0123456789abcdef"
BOARD = '''[[image]]
repo = "meta-agl"
machine = "qemux86-64"
target = "agl-image-minimal"
releng_machine = "qemux86-64"
kernel = "bzImage"
rootfs = "rootfs.ext4.xz"
tests = ["dumpjournal"]
arrive_minutes = 60
job_minutes = 60
'''
# The fake lavacli answers from state.json beside it and records every call; "leak" makes it print the token as 3.2.0 does.
FAKE = '''#!{python}
import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
state = json.load(open(os.path.join(here, "state.json")))
args = sys.argv[3:]
open(os.path.join(here, "calls"), "a").write(" ".join(sys.argv[1:]) + "\\n")
cfg = json.load(open(os.path.join(os.environ["XDG_CONFIG_HOME"], "lavacli.yaml")))["lab"]
if state.get("leak"):
    print("Unable to connect: http://u:%s@lab/RPC2" % cfg["token"], file=sys.stderr)
key = args[1] if args[0] == "jobs" else args[0]
if key in state.get("broken", []):
    sys.exit(1)
if key == "submit": print(state.get("job", "42"))
if key == "show": print(json.dumps({{"state": state.get("state", "Finished"), "health": state.get("health", "Complete")}}))
if key == "results": print(json.dumps(state.get("results", [])))
if key == "logs": print("log line", cfg["token"] if state.get("leak") else "")
'''
# The fake generator: fails while the file create-jobs.py.mode contains --fail.
CREATE = '''import sys
if "--fail" in open(__file__ + ".mode").read(): sys.exit("no template")
print("job:", " ".join(sys.argv[1:]))
'''


class Quiet(http.server.SimpleHTTPRequestHandler):
    """A web server handler that logs nothing."""

    def log_message(self, *args):
        """Drop the request log, so the test output stays readable."""
        pass


class Case(unittest.TestCase):
    """One fake builder, download server and lab per test."""

    def setUp(self):
        """Build the temporary tree described at the top of this file and start the local web server."""
        self.t = Path(tempfile.mkdtemp(prefix="lava-agent-test."))
        self.addCleanup(shutil.rmtree, self.t)
        self.nightly, self.server_root = self.t / "nightly", self.t / "server"
        image = self.nightly / "2026-11-27-0100/meta-agl/qemux86-64/agl-image-minimal"
        image.mkdir(parents=True)
        self.lava = image / "lava-report"
        self.lava.mkdir()
        files = {"bzImage": b"kernel", "rootfs.ext4.xz": b"rootfs"}
        for name, data in files.items():
            (image / name).write_bytes(data)
        self.sums = image / "agl-image-minimal.SHA256SUMS"
        self.sums.write_text("".join(f"{hashlib.sha256(d).hexdigest()}  {n}\n" for n, d in files.items()))
        self.served = self.server_root / "nightly" / image.relative_to(self.nightly)
        self.served.parent.mkdir(parents=True)
        handler = lambda *a, **k: Quiet(*a, directory=str(self.server_root), **k)  # noqa: E731
        self.web = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.web.serve_forever, daemon=True).start()
        self.addCleanup(self.web.server_close)
        self.addCleanup(self.web.shutdown)
        (self.t / "releng/utils").mkdir(parents=True)
        (self.t / "releng/utils/create-jobs.py").write_text(CREATE)
        self.mode = self.t / "releng/utils/create-jobs.py.mode"
        self.mode.write_text("")
        self.fake = self.t / "lavacli"
        self.fake.write_text(FAKE.format(python=sys.executable))
        self.fake.chmod(0o755)
        self.state()
        (self.t / "lab.toml").write_text(f'url = "https://lab.example.org/RPC2"\nusername = "ci"\ntoken = "{TOKEN}"\n')
        (self.t / "boards.toml").write_text(BOARD)
        self.output = io.StringIO()

    def state(self, **values):
        """Tell the fake lavacli how to behave: state, health, results, broken (calls that fail), leak (print the token), job."""
        (self.t / "state.json").write_text(json.dumps(values))

    def arrive(self):
        """The download server has pulled the image: copy it to the served folder."""
        shutil.copytree(self.sums.parent, self.served, dirs_exist_ok=True)

    def run_round(self):
        """One round of a freshly started agent (so each call also covers a restart); its output is collected."""
        lab = agent.Lab(self.t / "lab.toml", self.t / "config", str(self.fake))
        a = agent.Agent(lab, self.nightly, f"http://127.0.0.1:{self.web.server_port}", self.t / "boards.toml",
                        self.t / "releng")
        with contextlib.redirect_stdout(self.output):
            a.round()

    def calls(self, word):
        """How often the fake lavacli was called with this word, for example "submit"."""
        path = self.t / "calls"
        return sum(f" {word} " in f"{line} " for line in path.read_text().splitlines()) if path.exists() else 0

    def outcome(self):
        """The parsed result.toml, or None while the image is not done."""
        path = self.lava / "result.toml"
        return agent.tomllib.loads(path.read_text()) if path.exists() else None

    def old(self, path, minutes=120):
        """Make a file look this many minutes old, to pass a time limit without waiting."""
        then = time.time() - minutes * 60
        os.utime(path, (then, then))

    def test_waits_for_the_server_then_submits_once(self):
        """Nothing is submitted before the files are on the server; then exactly one job, also over more rounds."""
        self.run_round()
        self.assertIsNone(self.outcome())
        self.assertEqual(self.calls("submit"), 0)
        self.arrive()
        self.state(state="Running")
        self.run_round()
        self.run_round()
        self.assertEqual((self.lava / "job.id").read_text(), "42\n")
        self.assertEqual(self.calls("submit"), 1)
        self.assertIn("--test dumpjournal", (self.lava / "job.yaml").read_text())
        self.assertIsNone(self.outcome())

    def test_options_of_an_image_reach_the_generator(self):
        """releng_args of boards.toml are given to create-jobs.py, before --test."""
        (self.t / "boards.toml").write_text(BOARD + 'releng_args = ["--boot", "ramdisk", "--priority=low"]\n')
        self.arrive()
        self.state(state="Running")
        self.run_round()
        job = (self.lava / "job.yaml").read_text()
        self.assertRegex(job, r"--boot ramdisk --priority=low --test dumpjournal")

    def test_options_the_agent_sets_itself_are_refused(self):
        """An image cannot override machine, address, files, name, tests or output; also not by an abbreviation."""
        for bad in (["--kernel-img", "x"], ["--kern", "x"], ["--url=http://x"], ["-nfoo"], ["--test", "all"], ["--machine", "x"],
                    ["-o", "x"], "--boot", [""], ["a\nb"]):
            with self.subTest(bad=bad):
                (self.t / "boards.toml").write_text(BOARD + f"releng_args = {json.dumps(bad)}\n")
                with self.assertRaises(SystemExit) as raised:
                    self.run_round()
                self.assertIn("releng_args", str(raised.exception))

    def test_a_damaged_file_on_the_server_is_not_submitted(self):
        """A file with a wrong checksum is never tested, and in the end counts as not arrived."""
        self.arrive()
        (self.served / "rootfs.ext4.xz").write_bytes(b"half")
        self.run_round()
        self.assertEqual(self.calls("submit"), 0)
        self.old(self.sums)
        self.run_round()
        self.assertEqual(self.outcome()["outcome"], "not-arrived")

    def test_files_that_never_arrive(self):
        """After arrive_minutes the result says that the files did not arrive."""
        self.old(self.sums)
        self.run_round()
        self.assertEqual(self.outcome()["outcome"], "not-arrived")

    def test_a_broken_generator_is_an_error_not_not_arrived(self):
        """A fault of releng-scripts must not be blamed on the download server."""
        self.arrive()
        self.mode.write_text("--fail")
        self.old(self.sums)
        self.run_round()
        self.assertEqual(self.outcome()["outcome"], "error")

    def finish(self, **state):
        """Let the files arrive, run the submit round and the follow round, and return the result."""
        self.arrive()
        self.state(**state)
        self.run_round()
        self.run_round()
        return self.outcome()

    def test_pass(self):
        """A complete job without failed cases passes; lava.read-feedback does not count; job link and log are stored."""
        r = self.finish(results=[{"suite": "lava", "name": "read-feedback", "result": "fail"}])
        self.assertEqual((r["outcome"], r["job"], r["failed"]), ("pass", "42", []))
        self.assertEqual(r["job_url"], "https://lab.example.org/scheduler/job/42")
        self.assertIn("log line", (self.lava / "lava.log").read_text())

    def test_fail_names_the_cases(self):
        """A complete job with a failed case fails and names it."""
        r = self.finish(results=[{"suite": "1_dumpjournal", "name": "journal", "result": "fail"}])
        self.assertEqual((r["outcome"], r["failed"]), ("fail", ["1_dumpjournal.journal"]))

    def test_incomplete(self):
        """A job that the lab did not complete is reported as incomplete."""
        self.assertEqual(self.finish(health="Incomplete")["outcome"], "incomplete")

    def test_done_means_done(self):
        """An image with a result is not asked about again."""
        self.finish()
        before = self.calls("show")
        self.run_round()
        self.assertEqual(self.calls("show"), before)

    def test_a_job_that_takes_too_long_is_cancelled(self):
        """After job_minutes the job is cancelled once and the result is an error."""
        self.finish(state="Running")
        self.old(self.lava / "job.id")
        self.run_round()
        self.assertEqual(self.outcome()["outcome"], "error")
        self.assertEqual(self.calls("cancel"), 1)

    def test_a_failed_submit_is_never_repeated(self):
        """A submit that fails gives an error and no second job."""
        self.arrive()
        self.state(broken=["submit"])
        self.run_round()
        self.run_round()
        self.assertEqual((self.outcome()["outcome"], self.calls("submit")), ("error", 1))

    def test_an_interrupted_submit_is_never_repeated(self):
        """An agent that stopped between submit and job number does not submit again."""
        self.arrive()
        (self.lava / "submit.started").write_text("")
        self.run_round()
        self.assertEqual((self.outcome()["outcome"], self.calls("submit")), ("error", 0))

    def test_a_locked_image_is_left_to_the_other_agent(self):
        """Two agents never work on one image at the same time."""
        self.arrive()
        with open(self.lava / "agent.lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.run_round()
        self.assertEqual(self.calls("submit"), 0)

    def test_a_linked_result_folder_is_ignored(self):
        """A result folder that is a link, which a build job could plant, is not written through."""
        self.arrive()
        real = self.t / "elsewhere"
        self.lava.rename(real)
        self.lava.symlink_to(real)
        self.run_round()
        self.assertEqual(self.calls("submit"), 0)

    def test_a_leftover_partial_nightly_is_ignored(self):
        """Images of an unfinished or failed collect step are not tested."""
        self.arrive()
        (self.nightly / "2026-11-27-0100").rename(self.nightly / ".2026-11-27-0100.partial")
        self.run_round()
        self.assertEqual(self.calls("submit"), 0)

    def test_the_token_is_never_shown(self):
        """With a lavacli that prints the token, it appears in no output, no file and no command line."""
        for broken in (["validate"], ["submit"], []):
            with self.subTest(broken=broken):
                for name in ("result.toml", "submit.started", "job.id"):
                    (self.lava / name).unlink(missing_ok=True)
                self.arrive()
                self.state(leak=True, broken=broken)
                self.run_round()
                self.run_round()
        written = [p.read_text() for p in self.nightly.rglob("*") if p.is_file()]
        for text in [self.output.getvalue(), *written]:
            self.assertNotIn(TOKEN, text)
        self.assertIn("<token>", (self.lava / "lava.log").read_text())
        self.assertNotIn(TOKEN, (self.t / "calls").read_text())

    def test_a_token_that_could_break_the_url_is_refused(self):
        """Tokens that lavacli would show in pieces are refused, and the message does not show them."""
        for bad in ("abcdefgh/ijkl", "abcdefgh@ijkl", "short"):
            (self.t / "lab.toml").write_text(f'url = "https://lab/RPC2"\nusername = "ci"\ntoken = "{bad}"\n')
            with self.assertRaises(SystemExit) as stop:
                self.run_round()
            self.assertNotIn(bad[:6], str(stop.exception))

    def test_a_bad_answer_of_the_lab_ends_as_an_error(self):
        """An answer of the wrong shape ends as an error after the time limit instead of crashing the agent."""
        self.finish(results="no list")
        self.old(self.lava / "job.id")
        self.run_round()
        self.assertEqual(self.outcome()["outcome"], "error")

    @unittest.skipUnless(os.environ.get("LAVACLI_REAL"), "set LAVACLI_REAL to test the real lavacli")
    def test_real_lavacli_refused_login(self):
        """The real tool prints the token on a refused login, and the filter removes it."""
        class Refuse(Quiet):
            """A lab that answers every request with the status in the variable "code"."""

            def do_POST(self):
                """Refuse the XML-RPC call."""
                self.send_response(int(code))
                self.end_headers()
        web = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Refuse)
        threading.Thread(target=web.serve_forever, daemon=True).start()
        self.addCleanup(web.server_close)
        self.addCleanup(web.shutdown)
        lab_file = self.t / "real.toml"
        lab_file.write_text(f'url = "http://127.0.0.1:{web.server_port}/RPC2"\nusername = "ci"\ntoken = "{TOKEN}"\n')
        lab = agent.Lab(lab_file, self.t / "real-config", os.environ["LAVACLI_REAL"])
        for code in ("401", "404"):
            rc, out, err = lab.run("jobs", "show", "1")
            self.assertNotEqual(rc, 0)
            self.assertIn("<token>", out + err)  # lavacli did print it, and it was filtered
            self.assertNotIn(TOKEN[:6], out + err)


if __name__ == "__main__":
    unittest.main(verbosity=2)
