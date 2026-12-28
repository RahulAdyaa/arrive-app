"""Test an unpacked isolated-world script with a disposable Chrome for Testing profile."""
from argparse import ArgumentParser
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import tempfile
import time

from isolated_chrome import prepare_chrome

SITES = {"youtube": "www.youtube.com", "youtubeMusic": "music.youtube.com"}
CHECK = Path(__file__).with_suffix(".js").read_text()
REPORTER = r"""
chrome.runtime.onInstalled.addListener(async () => {
  await chrome.downloads.download({url:'data:text/plain,ready',filename:prefix+'ready-0-0.txt',saveAs:false})
  await chrome.tabs.create({url:TEST_PAGE})
})
chrome.runtime.onMessage.addListener((msg, sender) => {
  if (sender.id !== chrome.runtime.id || sender.frameId !== 0 || sender.tab?.incognito ||
      sender.origin !== new URL(TEST_PAGE).origin || !sender.documentId ||
      !/^[a-z-]+$/.test(msg.state)) return
  // Test-only output, no song text. Write to this disposable profile.
  const status = [msg.state, Number(msg.title === true), Number(msg.artist === true)].join('-')
  chrome.downloads.download({url:'data:text/plain,'+status,filename:prefix+status+'.txt',saveAs:false})
})
"""


def observe(proc, out, site, prefix):
    seen = set()
    deadline = time.monotonic() + 125
    while proc.poll() is None and time.monotonic() < deadline:
        for report in sorted(out.glob(prefix + "*.txt"), key=lambda path: path.stat().st_mtime_ns):
            status = report.stem[len(prefix):]
            if status in seen or not re.fullmatch(r"[a-z-]+-[01]-[01]", status):
                continue
            seen.add(status)
            stage, title, artist = status.rsplit("-", 2)
            print(site, stage, "title=" + title, "artist=" + artist, flush=True)
            if stage == "loaded":
                deadline = time.monotonic() + 142
            if stage.startswith("check-") or stage in ("ready", "loaded", "playing", "paused"):
                continue
            if status != "pass-1-1":
                return False
            # Downloads can finish out of order. Allow earlier markers to land.
            deadline = min(deadline, time.monotonic() + 3)
        if {"playing-1-1", "paused-1-1", "pass-1-1"}.issubset(seen):
            return True
        time.sleep(0.25)
    print(site, "no-completion", flush=True)
    return False


def check(site, video, headed):
    # A headless run can load the watch page without the YouTube Music app.
    return probe(site, SITES[site], "/watch?v=" + video, CHECK,
                 headed=site == "youtubeMusic" if headed is None else headed)


def probe(site, host, path, script, *, headed):
    """One origin, one temporary content script, no user profile or native bridge."""
    with tempfile.TemporaryDirectory(prefix="arrive-page-", dir="/private/tmp") as directory:
        root = Path(directory)
        profile = root / "profile"
        out = root / "reports"
        ext = root / "test"
        ext.mkdir()
        browser = prepare_chrome(profile, out, ext, headed=headed)
        prefix = secrets.token_hex(12) + "-"
        origin = "https://" + host
        (ext / "manifest.json").write_text(json.dumps({
            "manifest_version": 3, "version": "1.0", "name": "Arrive temporary page check",
            "incognito": "not_allowed", "permissions": ["downloads"],
            "background": {"service_worker": "report.js"},
            "content_scripts": [{
                "matches": [origin + "/*"], "js": ["check.js"],
                "world": "ISOLATED", "run_at": "document_start",
            }],
        }))
        (ext / "check.js").write_text(script)
        page = json.dumps(origin + path)
        (ext / "report.js").write_text(f"const prefix = {json.dumps(prefix)};\n" +
                                        REPORTER.replace("TEST_PAGE", page))
        proc = subprocess.Popen([
            *browser, "--mute-audio", "--autoplay-policy=no-user-gesture-required", "about:blank",
        ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            return observe(proc, out, site, prefix)
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=10)


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--site", choices=SITES)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--headed", action="store_true", default=None,
                      help="Show the temporary browser for both sites. Default for YouTube Music.")
    mode.add_argument("--headless", action="store_false", dest="headed",
                      help="Diagnostic only. Some sites serve a playerless page without a window.")
    args = parser.parse_args()
    video = os.environ.get("ARRIVE_TEST_VIDEO", "")
    if not re.fullmatch(r"[a-zA-Z0-9_-]{11}", video):
        raise SystemExit("Set ARRIVE_TEST_VIDEO to the ID of a public song")
    sites = [args.site] if args.site else SITES
    with ThreadPoolExecutor(max_workers=2) as workers:
        passed = list(workers.map(lambda site: check(site, video, args.headed), sites))
    raise SystemExit(0 if all(passed) else 2)
