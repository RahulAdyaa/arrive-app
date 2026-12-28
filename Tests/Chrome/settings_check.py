"""Verify Arrive's real options tab survives a focus change without granting any site."""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

from isolated_chrome import prepare_chrome


def check(work):
    extension = work / "extension"
    reports = work / "reports"
    shutil.copytree(Path(__file__).resolve().parents[2] / "Integrations/chrome/extension", extension)
    manifest = json.loads((extension / "manifest.json").read_text())
    assert "default_popup" not in manifest["action"]
    page = extension / manifest["options_page"]
    page.write_text(page.read_text().replace("</body>", '<script type="module" src="check.js"></script></body>'))
    with (extension / "worker.js").open("a") as worker:
        worker.write("\nchrome.runtime.onInstalled.addListener(() => chrome.runtime.openOptionsPage())\n")
    (extension / "check.js").write_text("""
const wait = () => new Promise(resolve => setTimeout(resolve, 100))
const here = await chrome.tabs.getCurrent()
const box = document.getElementById('youtubeMusic')
for (let i = 0; box.disabled && i < 50; ++i) await wait()
if (!here?.active || box.disabled || box.checked) throw new Error('Expected fresh settings tab')
box.click()
const cover = await chrome.tabs.create({url: 'about:blank', active: true})
await wait()
if ((await chrome.tabs.get(here.id)).active) throw new Error('Expected inactive settings')
await chrome.tabs.update(here.id, {active: true})
await wait()
const grants = await chrome.permissions.getAll()
if (!box.checked || grants.origins?.length || grants.permissions.includes('scripting')) {
  throw new Error('Selection or access changed')
}
await chrome.tabs.remove(cover.id)
await chrome.downloads.download({url: 'data:text/plain,ok', filename: 'survived.txt', saveAs: false})
""")
    command = prepare_chrome(work / "profile", reports, extension)
    with subprocess.Popen([*command, "about:blank"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as proc:
        try:
            deadline = time.monotonic() + 25
            while proc.poll() is None and time.monotonic() < deadline:
                if (reports / "survived.txt").is_file():
                    print("PASS — settings tab kept an unsaved choice across focus loss with no site access")
                    return
                time.sleep(0.1)
            raise SystemExit("Settings focus check failed")
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=10)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="arrive-options-", dir="/private/tmp") as folder:
        check(Path(folder))
