#!/usr/bin/env python3
"""Update in the app, with made-up apps, the real scripts and the real macOS around them.

  ARRIVE_BUILD_DIR=FOLDER Tests/update_smoke.py     FOLDER has the built Arrive.app or Arrive.app.off

Each case has its own app with its own name, so that it never meets the real
Arrive. The folder is in the home folder on purpose: in /tmp, macOS opens a
second copy of an open app, and in the home folder it doesn't. Never in
Documents, where macOS would ask the person.
"""
import hashlib, os, plistlib, shutil, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
FIXTURES = REPO / "Tests/Fixtures/updates"
BUILT = next(p for p in (Path(os.environ.get("ARRIVE_BUILD_DIR", REPO / "dist")).resolve() / n for n in ("Arrive.app", "Arrive.app.off")) if p.exists())
REGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
NOW = "9.9.9"
CACHES = Path.home() / "Library/Caches"


def program(folder):
    """The made-up Arrive, with the real way to start the script."""
    text = (REPO / "App/Updates.swift").read_text()
    def cut(name):
        start = text.index("    nonisolated static func " + name)
        return text[start:text.index("\n    }\n", start) + 7]
    (folder / "main.swift").write_text((FIXTURES / "OldArrive.swift").read_text())
    (folder / "Updates.swift").write_text("import Foundation\nenum Updates {\n" + cut("spawn") + cut("wait") + "}\n")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-target", os.uname().machine + "-apple-macos14.0", "-o", folder / "program",
                    folder / "main.swift", folder / "Updates.swift"], check=True)
    return folder / "program"


class Mac:
    def __init__(self, compiled, number):
        self.compiled = compiled
        self.root = Path(tempfile.mkdtemp(prefix="arrive-update-test-", dir=CACHES))
        self.name = f"Try{os.getpid() % 100000}x{number}"
        self.home = self.root / "home"
        self.app = self.home / f"Applications/{self.name}.app"
        self.data = self.home / "Library/Application Support" / self.name
        for folder in (self.app.parent, self.data, self.root / "bin", self.root / "files"): folder.mkdir(parents=True)
        self.data.chmod(0o700)
        self.tool("curl", 'while [ $# -gt 1 ]; do [ "$1" = -o ] && out="$2"; shift; done\n'
                          f'cp "{self.root}/files/${{1##*/}}" "$out" && printf 200\n')

    def tool(self, name, text):
        path = self.root / "bin" / name
        path.write_text("#!/bin/bash\n" + text)
        path.chmod(0o755)

    def make(self, app, version, script):
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/Resources").mkdir()
        shutil.copy(self.compiled, app / "Contents/MacOS" / self.name)
        shutil.copy(BUILT / "Contents/MacOS/arrivectl", app / "Contents/MacOS")
        (app / "Contents/Resources/get.sh").write_text(script.read_text().replace("Arrive", self.name))
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "local.rahuladyaa." + self.name, "CFBundleExecutable": self.name, "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version, "LSMinimumSystemVersion": "14.0", "LSUIElement": True, "TestFolder": str(self.root)}))
        subprocess.run(["codesign", "-f", "-s", "-", app], check=True, stderr=subprocess.DEVNULL)

    def start(self, version, script):
        """The old Arrive is open, and the new one is the latest release."""
        self.make(self.app, version, script)
        new = self.root / "new" / self.app.name
        self.make(new, NOW, REPO / "get.sh")
        file = self.root / f"files/{self.name}.zip"
        subprocess.run(["ditto", "-c", "-k", "--keepParent", new, file], check=True)
        file.with_suffix(".zip.sha256").write_text(hashlib.sha256(file.read_bytes()).hexdigest() + "\n")
        subprocess.run([REGISTER, "-u", new], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        shutil.rmtree(new.parent)
        subprocess.run(["open", self.app], check=True)
        self.until(lambda: self.events() == [version + " opens"])

    def events(self):
        file = self.root / "events"
        return file.read_text().splitlines() if file.exists() else []

    def until(self, done, seconds=20):
        end = time.time() + seconds
        while not done():
            if time.time() > end: raise TimeoutError("waited too long")
            time.sleep(.1)

    def log(self):
        file = self.data / "update.log"
        return file.read_text() if file.exists() else ""

    def scripts(self):
        """What is still at work: the script, and who waits for its end."""
        return subprocess.run(["pgrep", "-f", str(self.root) + "|" + self.name + " /"], stdout=subprocess.PIPE, text=True).stdout.split()

    def open(self):
        return subprocess.run(["pgrep", "-x", self.name], stdout=subprocess.PIPE, text=True).stdout.split()

    def click(self, says, seconds=60):
        (self.root / "press").touch()
        self.until(lambda: says in self.log(), seconds)
        time.sleep(2.5)  # Whoever waits for the script's end looks once a second.

    def version(self):
        return plistlib.loads((self.app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]

    def close(self):
        subprocess.run(["pkill", "-9", "-x", self.name])
        subprocess.run([REGISTER, "-u", self.app], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        shutil.rmtree(self.root, ignore_errors=True)


cases = []


def case(name):
    def add(body):
        cases.append((name, body))
        return body
    return add


for old in ("0.1.1", "0.1.2"):
    script = FIXTURES / f"get-{old}.sh"

    @case(f"{old}: a click on Update ends with the new one open")
    def works(m, old=old, script=script):
        m.start(old, script)
        m.click("Done.")
        return m.version() == NOW and len(m.open()) == 1 and m.events() == [f"{old} opens", f"{old} quits", f"{NOW} opens"]

    @case(f"{old}: a new one that doesn't start leaves the old one open")
    def comes_back(m, old=old, script=script):
        m.start(old, script)
        (m.root / f"crash-{NOW}").touch()
        m.click("the old one is back")
        return m.version() == old and len(m.open()) == 1 and m.events()[-1] == f"{old} opens"

    @case(f"{old}: a full disk leaves the old one open")
    def disk(m, old=old, script=script):
        m.start(old, script)
        m.tool("ditto", '[[ "$1" == -x ]] && exec /usr/bin/ditto "$@"; exit 1\n')
        m.click("Nothing was changed")
        return m.version() == old and len(m.open()) == 1 and m.events()[-1] == f"{old} opens"

    @case(f"{old}: one that won't quit stays as it is")
    def stays(m, old=old, script=script):
        m.start(old, script)
        (m.root / "stubborn").touch()
        m.click("Nothing was changed")
        return m.version() == old and len(m.open()) == 1 and m.events() == [f"{old} opens", f"{old} stays open", f"{old} hears 1"]


@case("this version: a click on Update ends with the next one open")
def next_one(m):
    m.start("0.1.4", REPO / "get.sh")
    m.click("Done.")
    return m.version() == NOW and len(m.open()) == 1 and m.events() == ["0.1.4 opens", "0.1.4 quits", f"{NOW} opens"] and "Quitting" in m.log()


@case("this version: a new one that doesn't start leaves the old one open")
def next_fails(m):
    m.start("0.1.4", REPO / "get.sh")
    (m.root / f"crash-{NOW}").touch()
    m.click("the old one is back")
    return m.version() == "0.1.4" and len(m.open()) == 1 and m.events()[-1] == "0.1.4 opens"


def result(item):
    number, (name, body), compiled = item
    mac = Mac(compiled, number)
    try:
        try: ok, why = body(mac), ""
        except Exception as error: ok, why = False, repr(error)
        return ok, ("PASS  " if ok else "FAIL  ") + name + ("" if ok else f"\n{mac.log()}\n{mac.events()} {why}")
    finally:
        mac.close()


if __name__ == "__main__":
    only = sys.argv[1] if len(sys.argv) > 1 else ""
    chosen = [c for c in cases if only in c[0]]
    with tempfile.TemporaryDirectory() as folder, ThreadPoolExecutor(5) as pool:
        compiled = program(Path(folder))
        failed = 0
        for ok, line in pool.map(result, [(i, c, compiled) for i, c in enumerate(chosen)]):
            failed += not ok
            print(line, flush=True)
    print(f"{len(chosen) - failed} of {len(chosen)} pass")
    raise SystemExit(1 if failed else 0)
