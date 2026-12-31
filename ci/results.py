#!/usr/bin/env python3
"""Read a run of the flight3d-ci job back from its log.

    python3 ci/results.py                    the run of the commit checked out here
    python3 ci/results.py <run-id>           that run
    python3 ci/results.py <run-id> <folder>  where the log and the screenshots go
                                             (default: $TMPDIR/flight3d-ci/<run-id>;
                                             "" as the run-id means the commit checked out here)

It waits for the run to finish (CI_WAIT_MINUTES, default 9; 0 = do not wait), prints every line
the job marked with `@@`, and writes each screenshot the job printed as <folder>/<name>.jpg after
checking it against the SHA-256 the job gave. The job uploads no artifacts; the log is all there is.

Exit status: 0 the run succeeded, 1 it did not, 3 it is still running.
Needs the `gh` command, run from inside a checkout of the repository.
"""
import base64
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time

BRANCH = os.environ.get("CI_BRANCH", "claude/flight-3d-ci")
WAIT_MINUTES = float(os.environ.get("CI_WAIT_MINUTES", "9"))
STAMP = re.compile(r"^\d{4}-\d{2}-\d{2}T[\d:.]+Z ?")


def gh(*args):
    done = subprocess.run(["gh", *args], capture_output=True, text=True, errors="replace")
    if done.returncode != 0:
        sys.exit(f"gh {' '.join(args)} failed:\n{done.stderr.strip()}")
    return done.stdout


def run_for_head():
    """The run of the commit that is checked out here. A run appears some seconds after its push, so
    the newest run on the branch can still be the one before; this asks for the commit by name."""
    head = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    runs = []
    for _ in range(9):
        runs = json.loads(gh("run", "list", "--branch", BRANCH, "--limit", "10", "--json", "databaseId,headSha"))
        mine = [r for r in runs if r["headSha"] == head]
        if mine:
            return str(mine[0]["databaseId"])
        time.sleep(10)
    if not runs:
        sys.exit(f"no run on {BRANCH} yet")
    print(f"no run for the commit checked out here ({head[:9]}): is it pushed? Showing the newest run instead.",
          file=sys.stderr)
    return str(runs[0]["databaseId"])


def main():
    run = sys.argv[1] if len(sys.argv) > 1 else ""
    if not run:
        run = run_for_head()
    folder = sys.argv[2] if len(sys.argv) > 2 else os.path.join(tempfile.gettempdir(), "flight3d-ci", run)
    os.makedirs(folder, exist_ok=True)

    deadline = time.time() + WAIT_MINUTES * 60
    while True:
        state = json.loads(gh("run", "view", run, "--json", "status,conclusion,headSha,createdAt,updatedAt"))
        if state["status"] == "completed":
            break
        if time.time() >= deadline:
            print(f"run {run} is still {state['status']} (commit {state['headSha'][:9]}); ask again later")
            sys.exit(3)
        print(f"run {run}: {state['status']} …", file=sys.stderr)
        time.sleep(45)
    print(f"run {run}: {state['conclusion']}  commit {state['headSha'][:9]}  "
          f"{state['createdAt']} → {state['updatedAt']}")

    log_path = os.path.join(folder, "run.log")
    with open(log_path, "w", encoding="utf-8") as f:
        f.write(gh("run", "view", run, "--log"))

    # Each line of the log is: job <tab> step <tab> time-stamp text
    rows = []
    with open(log_path, encoding="utf-8", errors="replace") as f:
        for raw in f:
            parts = raw.rstrip("\n").split("\t", 2)
            job, text = (parts[0], parts[2]) if len(parts) == 3 else ("", raw.rstrip("\n"))
            rows.append((job, STAMP.sub("", text.lstrip("\ufeff"))))
    several_jobs = len({job for job, _ in rows}) > 1

    shots, current, expected = {}, None, {}
    for job, text in rows:
        prefix = f"[{job}] " if several_jobs else ""
        begin = re.match(r"^=====BEGIN-SHOT (\S+)=====$", text)
        if begin:
            current = (job, begin.group(1))
            shots[current] = []
            continue
        if re.match(r"^=====END-SHOT \S+=====$", text):
            current = None
            continue
        if current:
            shots[current].append(text.strip())
            continue
        if text.startswith("@@"):
            print(prefix + text)
            m = re.match(r"^@@SHOT name=(\S+) .*sha256=([0-9a-f]{64})", text)
            if m:
                expected[(job, m.group(1))] = m.group(2)

    for (job, name), chunks in shots.items():
        try:
            data = base64.b64decode("".join(chunks), validate=True)
        except ValueError as e:
            print(f"screenshot {name}: the base64 in the log does not decode ({e})")
            continue
        stem = f"{re.sub(r'[^A-Za-z0-9._-]+', '-', job)}-{name}" if several_jobs else name
        path = os.path.join(folder, stem + ".jpg")
        with open(path, "wb") as f:
            f.write(data)
        digest = hashlib.sha256(data).hexdigest()
        verdict = "matches the job's SHA-256" if expected.get((job, name)) == digest else "DOES NOT MATCH the job's SHA-256"
        print(f"screenshot {name}: {path} ({len(data)} bytes, {verdict})")
    print(f"log: {log_path}")
    sys.exit(0 if state["conclusion"] == "success" else 1)


if __name__ == "__main__":
    main()
