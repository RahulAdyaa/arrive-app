"""Run only against a fresh profile of Google Chrome for Testing on macOS.

The second unpacked extension creates two local text downloads and briefly
defers filename confirmation so the jobs overlap. No server or remote site.
"""
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from isolated_chrome import prepare_chrome

ROOT = Path(__file__).resolve().parents[2]
APP = Path(os.environ.get("ARRIVE_BUILD_DIR", ROOT / "dist")) / "Arrive.app"
if not APP.exists():
    APP = APP.with_name("Arrive.app.off")  # A test build.
BIN = APP / "Contents/MacOS"
CHROME = ROOT / "Integrations/chrome"


def browser(work, env, seconds):
    profile = work / "browser"
    downloads = work / "downloads"
    fixture = work / "fixture"
    fixture.mkdir()
    extension = CHROME / "extension"
    with_music = env.get("ARRIVE_TEST_DOWNLOADS_WITH_MUSIC") == "1"
    if with_music:
        # The real worker with both optional sites granted, no network visit.
        extension = shutil.copytree(extension, work / "extension")
        manifest = extension / "manifest.json"
        data = json.loads(manifest.read_text())
        data["permissions"] += data.pop("optional_permissions")
        data["host_permissions"] = data.pop("optional_host_permissions")
        manifest.write_text(json.dumps(data))
    command = prepare_chrome(profile, downloads, f"{extension},{fixture}")
    for action in (["install", "install-media"] if with_music else ["install"]):
        subprocess.run([sys.executable, CHROME / "setup.py", action, "--chrome-data-dir", profile,
                        "--app", APP], env=env, check=True)
    (fixture / "manifest.json").write_text(json.dumps({
        "name": "Arrive local download fixtures", "manifest_version": 3,
        "version": "1.0", "permissions": ["downloads"],
        "background": {"service_worker": "test.js"}
    }))
    (fixture / "test.js").write_text("""
chrome.downloads.onDeterminingFilename.addListener((item, suggest) => {
    const filename = item.id % 2 ? 'Meeting notes.txt' : 'Reading list.txt'
    setTimeout(() => suggest({filename}), HOLD + (item.id % 2) * 1200)
    return true
})
chrome.runtime.onInstalled.addListener(() => {
    for (const index of [1, 2]) {
        chrome.downloads.download({
            url: 'data:text/plain;charset=utf-8,Arrive' + index + '-'.repeat(131072),
            filename: 'arrive-local-' + index + '.txt', saveAs: false
        })
    }
})
""".replace("HOLD", str(seconds * 1000)))
    return subprocess.Popen([*command, "about:blank"], env=env,
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)


def stop(process):
    if process.poll() is None:
        process.terminate()
        process.wait(timeout=10)


def run(work, seconds, manual):
    env = dict(os.environ, ARRIVE_HOME=str(work / "hub"))
    (work / "Makefile").write_text(f"all:\n\t@sleep {seconds + 8}\n")
    app = None
    if manual:
        app = subprocess.Popen([BIN / "Arrive", "-hasLaunched", "YES", "-notificationsOn", "NO",
                                "-keepAwake", "NO", "-notchHidden", "NO"], env=env)
    try:
        chrome = browser(work, env, seconds)
        try:
            task = subprocess.Popen([BIN / "arrivectl", "run", "make"], cwd=work, env=env)
            try:
                assert task.wait(timeout=seconds + 15) == 0
                time.sleep(15 if manual else 3)
                finished = list((work / "downloads").glob("*.txt"))
                print(f"Chrome for Testing finished {len(finished)} local downloads", flush=True)
                assert len(finished) == 2 and all(f.stat().st_size >= 131072 for f in finished)
            finally:
                stop(task)
        finally:
            stop(chrome)
    finally:
        if app:
            stop(app)


if __name__ == "__main__":
    if sys.argv[1:] == ["manual"]:
        with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="arrive-ui-") as tmp:
            run(Path(tmp), 20, True)
    elif len(sys.argv) == 2 and Path(sys.argv[1]).name.startswith("arrive-mix-"):
        run(Path(sys.argv[1]), 8, False)
    else:
        raise SystemExit("Specify manual or run the opt-in Swift test.")
