"""Drive the real extension and native host in a disposable browser profile.

Run via BrowserLiveTests. The test copy pre-grants one origin to isolate the
transport and player checks from the interactive permission sheet.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

from isolated_chrome import prepare_chrome

ROOT = Path(__file__).resolve().parents[2]
CHROME = ROOT / "Integrations/chrome"


def run(work, site):
    profile = work / "profile"
    extension = work / "extension"
    reports = work / "reports"
    app = Path(os.environ["ARRIVE_BUILD_DIR"]) / "Arrive.app"
    if not app.exists():
        app = app.with_name("Arrive.app.off")  # A test build.
    env = dict(os.environ, ARRIVE_HOME=str(work / "hub"))
    command = prepare_chrome(profile, reports, extension, headed=site == "youtubeMusic")
    subprocess.run([sys.executable, CHROME / "setup.py", "install-media",
                    "--chrome-data-dir", profile, "--app", app], env=env, check=True,
                   stdout=subprocess.DEVNULL)
    shutil.copytree(CHROME / "extension", extension)
    path = extension / "manifest.json"
    manifest = json.loads(path.read_text())
    hosts = manifest.pop("optional_host_permissions")
    origin = hosts[["youtube", "youtubeMusic"].index(site)]
    manifest["host_permissions"] = [origin]
    manifest["permissions"] += manifest.pop("optional_permissions")
    manifest["background"]["service_worker"] = "live.mjs"
    seek = env.get("ARRIVE_TEST_SEEK_NEXT") == "1"
    scripts = ["visibility.js"]
    video = env["ARRIVE_TEST_VIDEO"]  # The part after "v=" of any public song.
    page = origin[:-1] + "watch?v=" + video
    if seek:
        scripts.insert(0, "seek_next.js")
        shutil.copyfile(Path(__file__).with_name("seek_next.js"), extension / "seek_next.js")
        if site == "youtube":
            page += "&list=RD" + video + "&start_radio=1"
    manifest["content_scripts"] = [{"matches": [origin], "js": scripts}]
    path.write_text(json.dumps(manifest))
    # Only an explicit foreground test seeks and clicks Next on the page.
    # No fixture issues a bridge command or supplies metadata.
    background = env.get("ARRIVE_LONG_PAUSE") == "1" or env.get("ARRIVE_HIDDEN_TAB") == "1"
    milestones = ["seek-start", "seeked", "next-start", "next-playing", "unstable-start",
                  "ad-between", "seek-failed", "no-next", "next-failed", "fixture-error"] if seek else []
    (extension / "cover.html").write_text("<!doctype html><title>Arrive playback check</title>Hidden tab check")
    (extension / "live.mjs").write_text("""
import './worker.js'
chrome.runtime.onInstalled.addListener(() => {
  setTimeout(() => chrome.tabs.create({url:PAGE}), 1500)
})
const mark = state => chrome.downloads.download({
  url:'data:text/plain,'+state, filename:state+'.txt', saveAs:false
})
let player
chrome.tabs.onActivated.addListener(({tabId}) => {
  if (player === tabId) mark('visible-again')
})
chrome.runtime.onMessage.addListener((message, sender) => {
  if (!sender.tab || sender.frameId !== 0) return
  if (message === 'loaded' || message === 'visible-again' || MILESTONES.includes(message)) mark(message)
  if (message !== 'playing') return
  // The initial visibility event may already have happened when another
  // window covers Chrome. Verify the tab and the document independently.
  async function cover() {
    const tab = sender.tab
    await mark('playing')
    if (!BACKGROUND) return
    await new Promise(resolve => setTimeout(resolve, 3000))
    const blank = await chrome.tabs.create({url:chrome.runtime.getURL('cover.html'), windowId:tab.windowId, active:true})
    let failure = 'still-active'
    for (let i = 0; i < 30; ++i) {
      await new Promise(resolve => setTimeout(resolve, 500))
      if ((await chrome.tabs.get(tab.id)).active || !(await chrome.tabs.get(blank.id)).active) {
        failure = 'still-active'
        if (i === 3) await chrome.tabs.update(blank.id, {active:true})
        continue
      }
      const hidden = await chrome.tabs.sendMessage(tab.id, 'visibility', {documentId:sender.documentId})
      failure = hidden === 'visible' ? 'still-visible' : hidden === 'pip' ? 'in-pip' : 'no-visibility'
      if (hidden === 'hidden') {
        player = tab.id
        await mark('hidden')
        return
      }
    }
    await mark(failure)
  }
  cover().catch(() => mark('cover-error'))
})
""".replace("BACKGROUND", json.dumps(background)).replace("PAGE", json.dumps(page))
       .replace("MILESTONES", json.dumps(milestones)))
    (extension / "visibility.js").write_text("""
chrome.runtime.sendMessage('loaded')
const timer = setInterval(() => {
  const video = document.querySelector('ytmusic-player video.html5-main-video, #movie_player video.html5-main-video')
  if (!video || video.paused || video.currentTime < 2 ||
      document.querySelector('#movie_player.ad-showing, #movie_player.ad-interrupting, ytmusic-player[ad-playing]')) return
  clearInterval(timer)
  chrome.runtime.onMessage.addListener((message, sender, reply) => {
    if (message === 'visibility' && sender.id === chrome.runtime.id) {
      if (document.hidden) document.addEventListener('visibilitychange', () => {
        if (!document.hidden) chrome.runtime.sendMessage('visible-again')
      })
      reply(document.hidden ? 'hidden' : document.pictureInPictureElement ? 'pip' : 'visible')
    }
  })
  chrome.runtime.sendMessage('playing')
  if (typeof seekAndNext === 'function') seekAndNext(video).catch(() => chrome.runtime.sendMessage('fixture-error'))
}, 500)
""")
    proc = subprocess.Popen([*command, "--mute-audio", "--autoplay-policy=no-user-gesture-required",
                             "about:blank"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 480
        seen = set()
        while proc.poll() is None and time.monotonic() < deadline:
            for flag in ("loaded", "playing", "hidden", "visible-again", "cover-error", "still-visible",
                         "still-active", "no-visibility", "in-pip", *milestones):
                if flag not in seen and (reports / (flag + ".txt")).exists():
                    seen.add(flag)
                    print(site, flag, flush=True)
                    if flag in ("cover-error", "still-visible", "still-active", "no-visibility", "in-pip", "visible-again"):
                        raise SystemExit("Visibility check failed")
            if (work / "stop").exists():
                return
            time.sleep(0.2)
        raise SystemExit("Test browser ended early")
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=10)


if __name__ == "__main__":
    folder = Path(sys.argv[1])
    if folder.parent != Path("/private/tmp") or not folder.name.startswith("arrive-live-"):
        raise SystemExit("Use the disposable folder provided by BrowserLiveTests")
    run(folder, sys.argv[2])
