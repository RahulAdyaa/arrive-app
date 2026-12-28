#!/usr/bin/env python3
"""Measure optimized Arrive test bundles against a simultaneous display link.

Build the control once with:
    xcrun swiftc -O -parse-as-library Scripts/DisplayControl.swift -o /tmp/control
After cooling down, run:
    python3 Scripts/measure-pacing.py /tmp/control OUT STAGE.xctest [STAGE2.xctest ...]
The strict Swift assertion still controls the exit code. A shared slow interval
is context, not evidence of which process or the display caused the delay.
"""

import argparse
from bisect import bisect_left, bisect_right
import csv
import os
from pathlib import Path
import select
import subprocess
import sys


# The pointer rests, or an event warms up, for 100 ms before anything moves.
REST = 0.1


def compare(folder, dwell=True):
    with (folder / "notch-pacing.csv").open() as file:
        motion = list(csv.DictReader(file))
    with (folder / "control.csv").open() as file:
        control = list(csv.DictReader(file))
    if not motion or len(control) < 2:
        raise ValueError("Incomplete recording")
    rates = {int(row["requested_hz"]) for row in motion + control}
    if len(rates) != 1:
        raise ValueError("Test and control requested different rates")
    limit = 1.5 / rates.pop()
    times = [float(row["display_s"]) for row in control]
    gaps = [end - start for start, end in zip(times, times[1:])]
    if min(gaps) <= 0:
        raise ValueError("Control display clock did not advance monotonically")
    # Every CSV row ends an interval. Reconstruct only the unlogged baseline.
    first = float(motion[0]["display_s"]) - float(motion[0]["display_interval_ms"]) / 1000
    start = first
    counts = {"clean": 0, "overlap": 0, "uncovered": 0}
    resting = 0  # Clean ones that ended before the movement could begin.
    with (folder / "slow.csv").open("x", newline="") as file:
        writer = csv.writer(file)
        writer.writerow(["cycle", "phase", "progress", "start_s", "end_s", "display_interval_ms",
                         "control_status", "max_overlapping_control_ms"])
        for row in motion:
            end = float(row["display_s"])
            if end <= start:
                raise ValueError("Test display clock did not advance monotonically")
            if row["display_over_limit"] == "true":
                # Strictly positive overlap. A gap ending exactly at the start
                # or beginning exactly at the end is outside this interval.
                left = max(0, bisect_right(times, start) - 1)
                right = bisect_left(times, end)
                worst = max(gaps[left:right], default=None)
                if start < times[0] or end > times[-1]:
                    status = "uncovered"
                else:
                    status = "overlap" if worst > limit else "clean"
                counts[status] += 1
                resting += dwell and status == "clean" and row["phase"] == "open" and float(row["phase_s"]) < REST
                writer.writerow([row["cycle"], row["phase"], row["progress"], start, end,
                                 row["display_interval_ms"], status, worst * 1000 if worst else ""])
            start = end
    simultaneous = [gap for t, gap, u in zip(times, gaps, times[1:]) if t < end and u > first]
    summary = dict(intervals=len(motion), raw=sum(counts.values()), **counts, clean_moving=counts["clean"] - resting,
                   control_intervals=len(simultaneous), control_slow=sum(g > limit for g in simultaneous),
                   hz=round(len(motion) / (end - first), 2),
                   max_ms=round(max(float(row["display_interval_ms"]) for row in motion), 3))
    with (folder / "summary.csv").open("x", newline="") as file:
        writer = csv.DictWriter(file, fieldnames=summary.keys())
        writer.writeheader()
        writer.writerow(summary)
    print(folder.name, " ".join(f"{key}={value}" for key, value in summary.items()), flush=True)
    if times[0] > first or times[-1] < end:
        raise ValueError("Control did not cover the full measurement")


def run_test(helper, bundle, folder, args):
    env = dict(os.environ, ARRIVE_TEST_PACING=str(folder))
    env.pop("ARRIVE_PACING_CONTROL", None)
    if args.stretch:
        env["ARRIVE_TEST_STRETCH"] = "1"
    else:
        env.pop("ARRIVE_TEST_STRETCH", None)
    executable = bundle / "Contents/MacOS/ArrivePackageTests"
    command = [helper, "--test-bundle-path", executable, "--testing-library", "swift-testing",
               "--filter", "measureNotchPacing"]
    with (folder / "test.log").open("x") as log, subprocess.Popen(
            command, env=env, stdout=log, stderr=subprocess.STDOUT) as test:
        try:
            if args.sample:
                # Only sample this test helper, never the user's running app.
                try:
                    return test.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    subprocess.run(["/usr/bin/sample", str(test.pid), "10", "-mayDie", "-file",
                                    folder / "sample.txt"], timeout=30, check=True)
            return test.wait(timeout=120)
        finally:
            if test.poll() is None:
                test.kill()


def measure(helper, bundle, args):
    folder = args.output.resolve() / bundle.stem
    folder.mkdir(parents=True)
    print("Starting", folder, flush=True)
    with subprocess.Popen([args.control.resolve(), folder / "control.csv"],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as control:
        try:
            if not select.select([control.stdout], [], [], 10)[0] or control.stdout.readline() != b"ready\n":
                raise RuntimeError("No callback from the independent display link")
            result = run_test(helper, bundle.resolve(), folder, args)
        finally:
            control.stdin.close()
            try:
                control.wait(timeout=10)
            except subprocess.TimeoutExpired:
                control.kill()
                raise
        if control.returncode:
            raise RuntimeError("Display control failed")
    compare(folder)
    return int(result != 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--stretch", action="store_true")
    parser.add_argument("--sample", action="store_true", help="Diagnostic runs only, adds overhead")
    parser.add_argument("control", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("bundles", nargs="+", type=Path)
    args = parser.parse_args()
    developer = subprocess.check_output(["xcode-select", "-p"], text=True).strip()
    helper = Path(developer) / "usr/libexec/swift/pm/swiftpm-testing-helper"
    status = 0
    for bundle in args.bundles:
        try:
            status = max(status, measure(helper, bundle, args))
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
            print(bundle.name, error, file=sys.stderr, flush=True)
            status = 2
    return status


if __name__ == "__main__":
    sys.exit(main())
