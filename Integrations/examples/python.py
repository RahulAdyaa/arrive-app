#!/usr/bin/env python3
"""Report a simulated four-batch export using only Python's standard library."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from threading import Event
import uuid


def utc():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def main():
    args = sys.argv[1:]
    if any(arg not in ("--fast", "--fail") for arg in args):
        print("Usage: python.py [--fail] [--fast]", file=sys.stderr)
        return 64
    cli = Path(os.environ.get("ARRIVE_CLI") or Path(__file__).resolve().parents[2] / "dist/arrivectl")
    if not cli.is_absolute() or not os.access(cli, os.X_OK):
        print("Build Arrive or set ARRIVE_CLI to the absolute path of arrivectl.", file=sys.stderr)
        return 69

    stop = Event()
    exit_code = 0

    def cancel(signum, _frame):
        nonlocal exit_code
        exit_code = 128 + signum
        stop.set()

    signal.signal(signal.SIGINT, cancel)
    signal.signal(signal.SIGTERM, cancel)
    job = dict(v=1, type="activity", source="example.python", id=str(uuid.uuid4()),
               seq=0, title="Python export", startedAt=utc(), eta=None, action=None)

    def publish(state, progress):
        job.update(seq=job["seq"] + 1, state=state, progress=progress, updatedAt=utc())
        line = (json.dumps(job) + "\n").encode()
        # arrivectl verifies the acknowledgment. Retry the identical snapshot once.
        for attempt in range(2):
            result = subprocess.run([cli, "publish", job["source"]], input=line,
                                    stdout=subprocess.DEVNULL, start_new_session=True,
                                    stderr=subprocess.DEVNULL if attempt == 0 else None)
            if result.returncode == 0:
                return True
        return False

    # The second zero is a heartbeat after preparation, before batch one.
    for progress in (0, 0, 0.25, 0.5, 0.75):
        if not publish("running", progress):
            return 69
        if stop.wait(0.25 if "--fast" in args else 2):
            publish("cancelled", progress)
            return exit_code

    if "--fail" in args:
        return 1 if publish("failed", progress) else 69
    return 0 if publish("succeeded", 1) else 69


if __name__ == "__main__":
    sys.exit(main())
