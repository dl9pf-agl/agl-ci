#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Test nightly images in LAVA (agl-ci chapter 21). Runs on a build host, in its own container; no GitHub job runs here.

What it is for
  A nightly build publishes image folders in the builder's cache. For each image listed in boards.toml this program asks a LAVA
  lab to boot and test it, and writes the verdict beside the image. A LAVA result never fails a build here: it is a report.

Where it reads and writes (all below --nightly)
  <date>/<repo>/<machine>/<target>/               the image, written by nightly-collect.sh; only read
  <date>/<repo>/<machine>/<target>/lava-report/   the result folder, created empty by nightly-collect.sh; the only place written
    agent.lock       held while one agent works on this image
    job.yaml         the job description that was validated and submitted
    submit.started   written just before the submit; from then on there is never a second submit
    job.id           the LAVA job number; the file's age is the job's age
    lava.log         the job log
    result.toml      the verdict; once it exists the image is done
  The download server pulls the result folder like any other new file.

State and restarts
  There is no database and no queue. The files above are the whole state, so an agent that is stopped at any moment goes on
  where it was. Several agents may run side by side: the lock of a result folder gives each image to one of them at a time.

Flow of one image, one step per round (Agent.round, then Agent.advance)
  1. the image folder has its sums file: wait until the download server serves the same sums file, then download the kernel and
     the root file system from there and compare their sha256 (the lab will fetch them from the same address)
  2. create the job with releng-scripts (with the options of the image, key releng_args), let LAVA validate it, and submit it ONCE
  3. ask for the job until it is finished, then fetch the test results and the log
  4. write result.toml

Outcomes in result.toml
  pass          the lab completed the job and no test case failed
  fail          the lab completed the job and test cases failed
  incomplete    the lab did not complete the job
  not-arrived   the files were not complete on the download server in time
  error         anything else, including "we do not know whether a job exists": a person has to look

Failures
  A step that does not work is tried again every round until the time limit of its stage ends (arrive_minutes for the files,
  job_minutes for the job). Only then it becomes a result. The one exception is the submit: it is never repeated.

The token
  It is read from the lab file, written only into lavacli's configuration (a private folder, on a tmpfs in the container) and
  never given as an argument. lavacli 3.2.0 prints it in some error messages, so every byte lavacli prints is filtered before
  the agent looks at it, and everything the agent logs or writes is filtered again.
"""
import argparse
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import tomllib
import urllib.parse
import urllib.request
from pathlib import Path

# A nightly folder, the names used in paths and addresses, and a LAVA job number ("123", or "123.4" for a multinode job).
DATE = re.compile(r"\d{4}-\d{2}-\d{2}-\d{4}")
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
JOB = re.compile(r"\d+(\.\d+)?")
# lavacli puts the token unencoded into a URL. With "/" or "@" in it, the URL breaks apart and the error message shows a
# PIECE of the token, which no filter finds. LAVA tokens are letters and digits.
TOKEN = re.compile(r"[A-Za-z0-9._~-]{8,}")
# the keys of a boards.toml entry that become parts of paths, addresses or command arguments
NAMES = ("repo", "machine", "target", "releng_machine", "kernel", "rootfs")
# What the agent gives to create-jobs.py itself, so that "releng_args" of an image cannot change it. A long option is refused
# when it is the start of one of these, because argparse accepts "--kern" for "--kernel-img"; a short one when it starts with
# one of the letters (argparse accepts "-nNAME"). The keys of boards.toml that set them are named in the message.
RESERVED_LONG = {"--machine": "releng_machine", "--url": "the download server", "--kernel-img": "kernel",
                 "--rootfs-img": "rootfs", "--name": "the agent", "--test": "tests", "--output": "the agent",
                 "--help": "nothing", "--version": "nothing"}
RESERVED_SHORT = {"-u": "the download server", "-n": "the agent", "-o": "the agent", "-h": "nothing", "-v": "nothing"}


class Failed(Exception):
    """A step did not work this time. The caller tries it again in a later round, until the time limit of the stage ends."""


class Lab:
    """The connection to one LAVA lab through lavacli, with the token kept out of everything lavacli prints."""

    def __init__(self, lab_file, config_home, lavacli="lavacli"):
        """Read the lab file and write lavacli's configuration.

        lab_file: TOML with url (the XML-RPC address, .../RPC2), username and token.
        config_home: a private folder for lavacli's configuration; created with mode 0700 when missing.
        lavacli: the program to run.

        Stops the program (SystemExit) when the token holds characters that cannot be filtered. A missing file or key ends the
        program with Python's own error. The configuration file is opened with O_NOFOLLOW and mode 0600.
        """
        cfg = tomllib.loads(Path(lab_file).read_text())
        token = cfg["token"]
        if not TOKEN.fullmatch(token):
            raise SystemExit("lava agent: the token must be 8 or more letters, digits, . _ ~ - (else it cannot be filtered)")
        self.token = token
        # the web address of the lab for job links: the XML-RPC address without path and without any user part
        url = urllib.parse.urlsplit(cfg["url"])
        self.web = f"{url.scheme}://{url.netloc.split('@')[-1]}"
        home = Path(config_home)
        home.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd = os.open(home / "lavacli.yaml", os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as f:  # JSON is valid YAML
            json.dump({"lab": {"uri": cfg["url"], "username": cfg["username"], "token": token}}, f)
        self.env = {**os.environ, "XDG_CONFIG_HOME": str(home)}
        self.lavacli = lavacli

    def scrub(self, text):
        """The text with every occurrence of the token replaced.

        An exact replacement is enough because the accepted characters are never percent-encoded in a URL.
        """
        return text.replace(self.token, "<token>")

    def run(self, *args):
        """Run lavacli for this lab and return (exit status, standard output, error output), all of them already filtered.

        args: the words after "lavacli -i lab", for example "jobs", "show", "--json", "42".
        Raises Failed when the program cannot be started or does not end within ten minutes. A bad exit status is returned,
        not raised.
        """
        try:
            p = subprocess.run([self.lavacli, "-i", "lab", *args], env=self.env, capture_output=True, text=True,
                               errors="replace", timeout=600)
        except (OSError, subprocess.TimeoutExpired) as e:
            raise Failed(self.scrub(f"lavacli {' '.join(args[:2])}: {e}")) from None
        return p.returncode, self.scrub(p.stdout), self.scrub(p.stderr)

    def ok(self, *args):
        """Like run, but for calls that must succeed: return the output.

        Raises Failed when the exit status is not 0, with the end of the (filtered) error text.
        """
        rc, out, err = self.run(*args)
        if rc:
            raise Failed(f"lavacli {' '.join(args[:2])}: exit {rc}: {(err or out).strip()[-500:]}")
        return out


class Agent:
    """Walks over the result folders of the nightly area and moves each listed image one step further."""

    def __init__(self, lab, nightly, artifact_url, boards, releng):
        """Check the settings once, so that a wrong value stops the program at its start and not during a test.

        lab: a Lab.
        nightly: the nightly area of the builder's cache.
        artifact_url: the download server, as the lab reaches it; http or https, without a user name.
        boards: boards.toml, the list of images to test.
        releng: a checkout of releng-scripts.

        Stops the program (SystemExit) for a bad address, or for a name in boards.toml that could change a path or an address.
        """
        self.lab, self.nightly, self.releng = lab, Path(nightly), Path(releng)
        self.url = artifact_url.rstrip("/")
        if urllib.parse.urlsplit(self.url).scheme not in ("http", "https") or "@" in self.url:
            raise SystemExit("lava agent: the artifact URL must be http(s) without a user")
        self.boards = tomllib.loads(Path(boards).read_text())["image"]
        for board in self.boards:  # the names become paths and URLs
            for key in NAMES:
                if not NAME.fullmatch(board[key]):
                    raise SystemExit(f"lava agent: bad {key} in {boards}: {board[key]!r}")
            self.check_releng_args(board, boards)

    @staticmethod
    def check_releng_args(board, boards):
        """Stop the program (SystemExit) when "releng_args" of an image is not a list of plain strings, or sets an option that
        the agent sets itself (RESERVED_LONG, RESERVED_SHORT): that key of boards.toml would be silently overridden.

        board: one entry of boards.toml. boards: its file name, for the message.
        """
        args = board.get("releng_args", [])
        if not isinstance(args, list) or not all(isinstance(a, str) and 0 < len(a) <= 200 and "\n" not in a for a in args):
            raise SystemExit(f"lava agent: releng_args of {board['target']} in {boards} must be a list of short strings")
        for arg in args:
            long_start = arg.startswith("--") and len(arg) > 2
            clash = [k for k in RESERVED_LONG if long_start and k.startswith(arg.split("=", 1)[0])]
            if clash or (arg.startswith("-") and not arg.startswith("--") and arg[:2] in RESERVED_SHORT):
                raise SystemExit(f"lava agent: releng_args of {board['target']} in {boards}: {arg!r} is set by the agent itself "
                                 f"(from the keys of boards.toml or the agent): leave it out")

    def log(self, text):
        """One line on standard output (the container log), filtered."""
        print(self.lab.scrub(text), flush=True)

    def write(self, path, text):
        """Write a file of a result folder: filtered, and visible only when it is complete.

        The text goes to <name>.tmp first and is then renamed, so a reader (or the pull of the download server, which skips *.tmp)
        never sees half a file. An old .tmp is removed and the new one is created exclusively, so a link left there is not
        followed.
        """
        tmp = path.with_name(path.name + ".tmp")
        tmp.unlink(missing_ok=True)
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
        with os.fdopen(fd, "w") as f:
            f.write(self.lab.scrub(text))
        os.replace(tmp, path)

    def result(self, lava, outcome, message="", job="", failed=()):
        """Write result.toml, the verdict. After this the image is not looked at again.

        lava: the result folder. outcome: one of pass, fail, incomplete, not-arrived, error. message: why, for a person.
        job: the LAVA job number, empty when there is none. failed: the names of the failed test cases.
        """
        def text(value):  # a TOML string
            """A TOML string: JSON's quoting is valid TOML; DEL is the one control character JSON leaves alone."""
            return json.dumps(self.lab.scrub(value).replace("\x7f", " "), ensure_ascii=False)
        lines = [f"outcome = {text(outcome)}", f"message = {text(message)}", f"job = {text(job)}",
                 f"job_url = {text(f'{self.lab.web}/scheduler/job/{job}' if job else '')}",
                 f"failed = [{', '.join(text(name) for name in failed)}]"]
        self.write(lava / "result.toml", "\n".join(lines) + "\n")
        self.log(f"{lava.relative_to(self.nightly)}: {outcome} {message}".rstrip())

    # --- stage 1: the files on the download server ---
    def arrived(self, url, sums_name, local_sums, wanted):
        """Does the download server serve this image completely?

        url: the image folder on the server. sums_name: the name of the sums file. local_sums: its content on this builder.
        wanted: the files the job will use.

        Returns None when yes, else the reason as text (the caller waits). The server must serve the very same sums file, and
        each wanted file must have the sha256 listed there; the files are downloaded for that, a block at a time. Raises Failed
        when the sums file of the image does not even list a wanted file, which waiting cannot repair.
        """
        # lines are "<sha256>  <name>" (sha256sum); a leading "*" marks binary mode
        sums = dict(line.split(maxsplit=1)[::-1] for line in local_sums.decode().splitlines() if line.strip())
        sums = {name.strip().lstrip("*"): digest for name, digest in sums.items()}
        missing = [name for name in wanted if name not in sums]
        if missing:
            raise Failed(f"not in the sums file of the image: {', '.join(missing)}")
        try:
            with urllib.request.urlopen(f"{url}/{sums_name}", timeout=60) as r:
                if r.read(len(local_sums) + 1) != local_sums:
                    return "the sums file on the server differs"
            for name in wanted:
                digest = hashlib.sha256()
                with urllib.request.urlopen(f"{url}/{name}", timeout=300) as r:
                    while block := r.read(1 << 20):
                        digest.update(block)
                if digest.hexdigest() != sums[name]:
                    return f"{name} on the server has the wrong sha256"
        except OSError as e:  # includes HTTP errors and timeouts
            return f"not on the server: {e}"
        return None

    # --- stage 2: create and submit ---
    def submit(self, board, date, lava, sums):
        """Steps 1 and 2: check the files, create the job, validate it and submit it once.

        board: the entry of boards.toml. date: the nightly. lava: the result folder. sums: the sums file of the image.

        Before submit.started is written, every problem raises (Failed or OSError) and a later round tries again. After it, a
        failed or unclear submit becomes the result "error": a job may exist in the lab, so nothing is repeated.
        """
        url = f"{self.url}/nightly/{date}/{board['repo']}/{board['machine']}/{board['target']}"
        reason = self.arrived(url, sums.name, sums.read_bytes(), [board["kernel"], board["rootfs"]])
        if reason:
            raise Failed(reason)
        # releng-scripts turns machine, file addresses and test names into the job description; releng_args are the further
        # options of this image (for example how it boots), put before --test, which takes a list
        cmd = [sys.executable, "-B", str(self.releng / "utils/create-jobs.py"), "--machine", board["releng_machine"],
               "--url", url, "--kernel-img", board["kernel"], "--rootfs-img", board["rootfs"],
               "--name", f"AGL-nightly-{date}-{board['target']}-{board['machine']}",
               *board.get("releng_args", []), "--test", *board["tests"]]
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
        if p.returncode:
            raise Failed(f"create-jobs.py: {p.stderr.strip()[-500:]}")
        job_file = lava / "job.yaml"
        self.write(job_file, p.stdout)
        self.lab.ok("jobs", "validate", str(job_file))
        # From here on there is no second try: a repeated submit would fill the queue of the lab.
        self.write(lava / "submit.started", "")
        try:
            job = self.lab.ok("jobs", "submit", str(job_file)).strip()
        except Failed as e:
            self.result(lava, "error", f"submit failed, look in LAVA before anything else: {e}")
            return
        if not JOB.fullmatch(job):
            self.result(lava, "error", f"submit gave no job number: {job[:200]}")
            return
        self.write(lava / "job.id", job + "\n")
        self.log(f"{lava.relative_to(self.nightly)}: submitted job {job}")

    # --- stages 3 and 4: wait, collect, report ---
    def follow(self, board, lava, job):
        """Steps 3 and 4: ask for the job; when it is finished, store the log and write the result.

        While the job is not finished this does nothing, until job_minutes are over: then the job is cancelled and the result is
        "error". The case lava.read-feedback fails in healthy runs and is ignored. Raises on answers that cannot be read.
        """
        info = json.loads(self.lab.ok("jobs", "show", "--json", job))
        if info["state"] != "Finished":
            if self.age(lava / "job.id") > board["job_minutes"]:
                self.lab.run("jobs", "cancel", job)
                self.result(lava, "error", f"not finished after {board['job_minutes']} minutes, cancelled", job)
            return
        results = json.loads(self.lab.ok("results", job, "--json"))
        self.write(lava / "lava.log", self.lab.ok("jobs", "logs", job))
        failed = [f"{r['suite']}.{r['name']}" for r in results if r["result"] == "fail"]
        failed = [name for name in failed if name != "lava.read-feedback"]
        if info["health"] != "Complete":
            self.result(lava, "incomplete", f"LAVA health: {info['health']}", job, failed)
        else:
            self.result(lava, "fail" if failed else "pass", "", job, failed)

    @staticmethod
    def age(path):
        """Minutes since the file was written."""
        return (time.time() - path.stat().st_mtime) / 60

    def advance(self, board, date, lava):
        """One step for one image, chosen by the files that exist. The caller holds the lock of the folder.

        No sums file yet: nothing to do. job.id: follow the job. submit.started without job.id: the agent stopped during a submit,
        report "error". Neither: submit.

        A step that raises is tried again in later rounds while its stage is young (counted from job.id, or from the sums file
        before the submit). When the time is over it becomes a result: "not-arrived" if the files did not reach the server,
        else "error".
        """
        sums = lava.parent / f"{board['target']}.SHA256SUMS"
        if not sums.is_file() or sums.is_symlink():
            return
        job_id, started = lava / "job.id", lava / "submit.started"
        stage, limit = (job_id, board["job_minutes"]) if job_id.exists() else (sums, board["arrive_minutes"])
        job = ""
        try:
            if job_id.exists():
                job = job_id.read_text().strip()
                if not JOB.fullmatch(job):
                    self.result(lava, "error", "job.id holds no job number")
                    return
                self.follow(board, lava, job)
            elif started.exists():
                self.result(lava, "error", "a submit was started and no job number saved: look in LAVA")
            else:
                self.submit(board, date, lava, sums)
        except (Failed, OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired) as e:  # also bad answers of LAVA
            if self.age(stage) <= limit:
                self.log(f"{lava.relative_to(self.nightly)}: {e}; trying again")
                return
            # these messages mean "the server does not have the image"; everything else is a problem on our side or the lab's
            late = stage == sums and str(e).startswith(("not on the server", "the sums file", board["kernel"], board["rootfs"]))
            self.result(lava, "not-arrived" if late else "error", str(e), job)

    def round(self):
        """Look at every unfinished image once.

        Skipped: folders that are not below a dated nightly (for example .partial), links, folders with a result, and folders
        that another agent holds. A surprise in one folder is logged and does not stop the others.
        """
        for board in self.boards:
            for lava in sorted(self.nightly.glob(f"*/{board['repo']}/{board['machine']}/{board['target']}/lava-report")):
                date = lava.relative_to(self.nightly).parts[0]
                if not DATE.fullmatch(date) or lava.is_symlink() or (lava / "result.toml").exists():
                    continue
                try:
                    # an exclusive lock that does not wait; it is released when the file is closed, also if the agent dies
                    fd = os.open(lava / "agent.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o644)
                    with os.fdopen(fd) as lock:
                        try:
                            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        except BlockingIOError:
                            continue  # another agent works on it
                        # look again under the lock: another agent may have finished the image meanwhile
                        if not (lava / "result.toml").exists():
                            self.advance(board, date, lava)
                except Exception as e:  # one broken image must not stop the others
                    self.log(f"{lava.relative_to(self.nightly)}: {type(e).__name__}: {e}")


def main():
    """Read the options (each also an environment variable, the way the container sets them) and run rounds until stopped."""
    here = Path(__file__).resolve().parent
    env = os.environ.get
    p = argparse.ArgumentParser(description="Test nightly images in LAVA. Every option has an environment variable.")
    p.add_argument("--nightly", default=env("AGL_LAVA_NIGHTLY"), help="the nightly area of the builder's cache")
    p.add_argument("--artifact-url", default=env("AGL_LAVA_ARTIFACT_URL"), help="the download server, as LAVA reaches it")
    p.add_argument("--lab", default=env("AGL_LAVA_LAB", "/etc/agl-lava/lab.toml"), help="url, username, token")
    p.add_argument("--releng", default=env("AGL_LAVA_RELENG", "/opt/releng-scripts"), help="a checkout of releng-scripts")
    p.add_argument("--boards", default=env("AGL_LAVA_BOARDS", str(here / "boards.toml")))
    p.add_argument("--lavacli", default=env("AGL_LAVA_LAVACLI", "lavacli"))
    p.add_argument("--config-home", default=env("AGL_LAVA_CONFIG_HOME", "/tmp/agl-lava"), help="for lavacli's config; tmpfs")
    p.add_argument("--interval", type=int, default=60, help="seconds between two rounds")
    p.add_argument("--once", action="store_true", help="one round, then end")
    a = p.parse_args()
    if not a.nightly or not a.artifact_url:
        p.error("--nightly and --artifact-url are required")
    agent = Agent(Lab(a.lab, a.config_home, a.lavacli), a.nightly, a.artifact_url, a.boards, a.releng)
    while True:
        agent.round()
        if a.once:
            return
        time.sleep(a.interval)


if __name__ == "__main__":
    main()
