#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Turn a nightly run red when the LAVA test of one of its images fails (agl-ci chapter 21, "Raising the bar").

A job of layer-ci.yml on a hosted runner. It needs no token: it only reads the result.toml files that the agents wrote and the
download server publishes. boards.toml says per image how strict it is, separately for the two kinds of run (keys gate_nightly
and gate_pr, both default report). This job judges nightly runs, so it reads gate_nightly; gate_pr is for the runs of pull
requests, whose LAVA tests are not built yet (manual chapter 21, "Not done"). Both keys are checked, so that a typo in either
is found now. The levels:
  report  (default) the result never changes the colour of the run; it is not even waited for
  tests   red when the lab ran the job and it failed or did not complete; a missing result or an agent error only warns
  strict  red unless the result is "pass"

Flow, in the order it runs:
  1. pick the images of this run that have a gate other than "report"
  2. ask for their result files until all are there, or the time for them is up
  3. judge each; exit 1 when one is red, 2 when the settings are wrong
"""
import argparse
import json
import os
import sys
import time
import tomllib
import urllib.request
from pathlib import Path

# the keys of boards.toml that set the level, per kind of run; this job reads the first one
KEYS = ("gate_nightly", "gate_pr")
# which outcomes turn a run red, per gate level of boards.toml; "no result" means none arrived in time
RED = {"report": (), "tests": ("fail", "incomplete"), "strict": ("fail", "incomplete", "not-arrived", "error", "no result")}


class Settings(Exception):
    """boards.toml is wrong: the gate ends with exit status 2, so that a mistake there is never read as "all green"."""


def gated(boards, matrix):
    """The images this run has to be judged for.

    boards: the entries of boards.toml. matrix: the build matrix of the run, {"include": [{repo, machine, target, ...}]}.
    Returns the entries whose gate_nightly is not "report" and that the run built (each with its level as "level"): waiting for
    an image that was never built would only run into the time limit. Raises Settings for an unknown level in gate_nightly or
    gate_pr, also on an image that was not built.
    """
    built = {(row.get("repo"), row.get("machine"), row.get("target")) for row in matrix.get("include", [])}
    chosen = []
    for board in boards:
        for key in KEYS:
            if board.get(key, "report") not in RED:
                raise Settings(f"{key} of {board.get('target')} must be one of {', '.join(RED)}: {board[key]!r}")
        level = board.get("gate_nightly", "report")
        if level != "report" and (board["repo"], board["machine"], board["target"]) in built:
            chosen.append({**board, "level": level})
    return chosen


def fetch(url):
    """The parsed result file behind this address, or None while there is none to read.

    None covers "not there yet" and "server does not answer": the caller tries again. A file that is there but is no TOML
    counts as the outcome "error". At most 64 KiB are read.
    """
    try:
        with urllib.request.urlopen(url, timeout=60) as r:
            text = r.read(65536).decode()
    except (OSError, UnicodeDecodeError):  # not there yet, or the server does not answer
        return None
    try:
        return tomllib.loads(text)
    except tomllib.TOMLDecodeError:
        return {"outcome": "error", "message": "the result file cannot be parsed"}


def main(argv=None):
    """Judge one nightly and return the exit status: 0 green, 1 red, 2 wrong settings.

    argv: the options, for the tests; None means the command line. The defaults come from the environment of the workflow job.
    """
    env = os.environ.get
    p = argparse.ArgumentParser(description="Judge the LAVA results of a nightly run.")
    p.add_argument("--url", default=env("AGL_LAVA_RESULTS_URL"), help="the download server (nightly/ lies below it)")
    p.add_argument("--date", default=env("NIGHTLY_DATE"), help="the nightly, YYYY-MM-DD-HHMM")
    p.add_argument("--matrix", default=env("MATRIX"), help="the build matrix of the run, JSON")
    p.add_argument("--boards", default=str(Path(__file__).resolve().parent / "boards.toml"))
    p.add_argument("--interval", type=float, default=60, help="seconds between two looks")
    p.add_argument("--max-minutes", type=float, default=350, help="end of waiting, whatever the boards allow")
    a = p.parse_args(argv)
    if not a.url or not a.date or not a.matrix:
        p.error("--url, --date and --matrix are required")
    try:
        pending = gated(tomllib.loads(Path(a.boards).read_text())["image"], json.loads(a.matrix))
    except Settings as e:
        print(f"lava gate: {e}")
        return 2
    # the usual case while every image is "report": nothing to wait for, the job ends at once
    if not pending:
        print("lava gate: no image of this run has a gate: results are reports only")
        return 0

    # One loop over all gated images, so that a slow one does not delay the verdict on another. monotonic(): a clock change on
    # the runner cannot shorten or lengthen the waiting. "red" collects whether any image failed its gate.
    start, red = time.monotonic(), False
    while pending:
        for board in list(pending):
            name = f"{board['repo']}/{board['machine']}/{board['target']}"
            result = fetch(f"{a.url.rstrip('/')}/nightly/{a.date}/{name}/lava-report/result.toml")
            # as long as the agent itself may need for this image, capped below the time limit of the workflow job
            limit = min(board["arrive_minutes"] + board["job_minutes"], a.max_minutes)
            if result is None and (time.monotonic() - start) / 60 < limit:
                continue
            pending.remove(board)
            result = result or {"outcome": "no result", "message": f"none after {limit:.0f} minutes"}
            # an outcome the agent never writes is treated like "error"
            outcome = str(result.get("outcome"))
            if outcome not in ("pass", *RED["strict"]):
                outcome = "error"
            bad = outcome in RED[board["level"]]
            red = red or bad
            word = "RED " if bad else "ok  " if outcome == "pass" else "warn"
            # The file comes from a build host: print its texts with repr(), so that no line can act as a workflow command.
            print(f"{word} {name} (gate_nightly {board['level']}): {outcome}; job {str(result.get('job_url', ''))[:200]!r}; "
                  f"{str(result.get('message', ''))[:200]!r}", flush=True)
        if pending:
            time.sleep(a.interval)
    return 1 if red else 0


if __name__ == "__main__":
    sys.exit(main())
