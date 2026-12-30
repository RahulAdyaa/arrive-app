#!/usr/bin/env python3
"""Update in the app, with made-up apps, the real scripts and the real macOS around them.

  ARRIVE_BUILD_DIR=FOLDER Tests/update_smoke.py     FOLDER has the built Arrive.app or Arrive.app.off
  Tests/update_smoke.py --public FILES              only on GitHub: the real earlier releases update to FILES

Each case has its own app with its own name, so that it never meets the real
Arrive. The folder is in the home folder on purpose: in /tmp, macOS opens a
second copy of an open app, and in the home folder it doesn't. Never in
Documents, where macOS would ask the person.
"""
import hashlib, os, plistlib, re, shutil, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
FIXTURES = REPO / "Tests/Fixtures/updates"
BUILT = next((p for p in (Path(os.environ.get("ARRIVE_BUILD_DIR", REPO / "dist")).resolve() / n for n in ("Arrive.app", "Arrive.app.off")) if p.exists()), None)
REGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
NOW = "9.9.9"
CACHES = Path.home() / "Library/Caches"


SWIFTC = ["xcrun", "swiftc", "-swift-version", "5", "-target", os.uname().machine + "-apple-macos14.0"]


def starter(folder):
    """Arrive's real code that starts the script."""
    text = (REPO / "App/Updates.swift").read_text()
    def cut(name):
        start = text.index("    nonisolated static func " + name)
        return text[start:text.index("\n    }\n", start) + 7]
    (folder / "Updates.swift").write_text("import Foundation\nenum Updates {\n" + cut("spawn") + cut("wait") + "}\n")
    return folder / "Updates.swift"


def program(folder):
    """The made-up Arrive."""
    (folder / "main.swift").write_text((FIXTURES / "OldArrive.swift").read_text())
    subprocess.run([*SWIFTC, "-o", folder / "program", folder / "main.swift", starter(folder)], check=True)
    return folder / "program"


def library(folder):
    """For an old Arrive that can't be asked from outside. See press.c."""
    (folder / "press.swift").write_text('''import Foundation
@_cdecl("arrive_press") public func press(_ script: UnsafePointer<CChar>, _ log: UnsafePointer<CChar>) {
    guard let pid = try? Updates.spawn(["/bin/bash", String(cString: script)], log: URL(fileURLWithPath: String(cString: log))) else { return }
    _ = Updates.wait(pid)
}
''')
    subprocess.run(["xcrun", "cc", "-mmacosx-version-min=14.0", "-c", FIXTURES / "press.c", "-o", folder / "press.o"], check=True)
    subprocess.run([*SWIFTC, "-emit-library", "-module-name", "Press", "-o", folder / "press.dylib", folder / "press.swift", starter(folder), folder / "press.o"], check=True)
    return folder / "press.dylib"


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

    def start(self, version, script, env=()):
        """The old Arrive is open, and the new one is the latest release."""
        self.make(self.app, version, script)
        new = self.root / "new" / self.app.name
        self.make(new, NOW, REPO / "get.sh")
        file = self.root / f"files/{self.name}.zip"
        subprocess.run(["ditto", "-c", "-k", "--keepParent", new, file], check=True)
        file.with_suffix(".zip.sha256").write_text(hashlib.sha256(file.read_bytes()).hexdigest() + "\n")
        subprocess.run([REGISTER, "-u", new], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        shutil.rmtree(new.parent)
        subprocess.run(["open", *(word for pair in env for word in ("--env", pair)), self.app], check=True)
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


@case("the test library starts the script as a click does")
def pressed(m):
    m.start("0.1.1", FIXTURES / "get-0.1.1.sh", [
        f"DYLD_INSERT_LIBRARIES={m.compiled.parent / 'press.dylib'}", f"ARRIVE_TEST_PRESS={m.root}/library", f"ARRIVE_TEST_LOG={m.data}/update.log",
        f"HOME={m.home}", f"TMPDIR={m.root}", f"PATH={m.root}/bin:/usr/bin:/bin:/usr/sbin:/sbin"])
    (m.root / "library").touch()
    m.until(lambda: "Done." in m.log(), 60)
    return m.version() == NOW and len(m.open()) == 1 and m.events() == ["0.1.1 opens", "0.1.1 quits", f"{NOW} opens"]


def public(files):
    """The gate before a release: people have these versions, and a click on
    Update in them has to end with the new one. Real apps, real folders, real
    macOS. Only the address of the download is ours."""
    if os.environ.get("GITHUB_ACTIONS") != "true": raise SystemExit("--public installs for real. It runs only on GitHub.")
    from install_smoke import GITHUB, GitHub, curl
    app, data = Path.home() / "Applications/Arrive.app", Path.home() / "Library/Application Support/Arrive"
    claude = Path.home() / ".claude/settings.json"
    domain = "local.rahuladyaa.Arrive"
    there = [str(path) for path in (app, Path("/Applications/Arrive.app"), data, claude) if path.exists()]
    if there: raise SystemExit("This Mac isn't empty: " + ", ".join(there))
    root = Path(tempfile.mkdtemp())
    (root / "bin").mkdir()
    curl(root / "bin/curl", GitHub(files).server_port, root / "elsewhere")
    path = f"{root}/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    subprocess.run(["ditto", "-x", "-k", files / "Arrive.zip", root / "new"], check=True)
    def about(app): return plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
    new = about(root / "new/Arrive.app")
    shutil.rmtree(root / "new")
    latest = subprocess.check_output(["/usr/bin/curl", "-fsSLI", "-o", "/dev/null", "-w", "%{url_effective}", f"{GITHUB}releases/latest"], text=True)
    latest = re.search(r"/tag/v([0-9.]+)$", latest).group(1)
    press = library(root)
    def pids(): return subprocess.run(["pgrep", "-x", "Arrive"], stdout=subprocess.PIPE, text=True).stdout.split()
    def until(done, seconds, what):
        end = time.time() + seconds
        while not done():
            assert time.time() < end, what
            time.sleep(.2)
    for old in dict.fromkeys(["0.1.1", "0.1.2", latest]):
        folder = root / old
        folder.mkdir()
        for name in ("Arrive.zip", "Arrive.zip.sha256"):
            subprocess.run(["/usr/bin/curl", "-fsSL", "--retry", "3", "-o", folder / name, f"{GITHUB}releases/download/v{old}/{name}"], check=True)
        subprocess.run(["shasum", "-a", "256", "-c", "Arrive.zip.sha256"], cwd=folder, check=True)
        app.parent.mkdir(exist_ok=True)
        subprocess.run(["ditto", "-x", "-k", folder / "Arrive.zip", app.parent], check=True)
        assert about(app) == old
        # Somebody who uses it: settings that aren't the usual ones, and Claude connected.
        data.mkdir(mode=0o700)
        (data / "arrivectl").symlink_to(app / "Contents/MacOS/arrivectl")
        claude.parent.mkdir(exist_ok=True)
        claude.write_text('{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "\\"' + str(data / "arrivectl") + '\\" agent-hook claude"}]}]}}\n')
        before = claude.read_bytes()
        subprocess.run(["defaults", "write", domain, "agentProviders", "-array", "claude"], check=True)
        settings = {"showDownloadFileNames": False, "showShelf": False, "notchHidden": True, "hasLaunched": True}
        for key, value in settings.items(): subprocess.run(["defaults", "write", domain, key, "-bool", str(value).lower()], check=True)
        log, asks = data / "update.log", tuple(map(int, old.split("."))) >= (0, 1, 3)
        env = ["--env", "PATH=" + path]
        if not asks: env += ["--env", f"DYLD_INSERT_LIBRARIES={press}", "--env", f"ARRIVE_TEST_PRESS={root}/press", "--env", f"ARRIVE_TEST_LOG={log}"]
        subprocess.run(["open", *env, app, *(["--args", "--update-now"] if asks else [])], check=True)
        until(pids, 30, "The old one didn't open")
        first = pids()
        if not asks:
            until(lambda: (data / "hub.sock").is_socket(), 30, "The old one isn't ready")
            time.sleep(3)
            assert pids() == first and len(first) == 1
            (root / "press").touch()
        try: until(lambda: log.exists() and ("Done." in log.read_text() or "othing was changed" in log.read_text() or "didn't" in log.read_text()), 120, "The update didn't end")
        finally: print(log.read_text() if log.exists() else "No log", flush=True)
        assert "Done." in log.read_text(), f"{old}: the update failed"
        time.sleep(3)
        now = pids()
        assert about(app) == new and len(now) == 1 and now != first, f"{old}: {about(app)} is there, and {now} is open"
        assert subprocess.check_output(["ps", "-p", now[0], "-o", "comm="], text=True).strip() == str(app / "Contents/MacOS/Arrive")
        assert claude.read_bytes() == before, f"{old}: Claude's settings changed"
        assert os.readlink(data / "arrivectl") == str(app / "Contents/MacOS/arrivectl")
        assert "arrivectl" in subprocess.check_output([data / "arrivectl", "--help"], text=True)
        kept = plistlib.loads(subprocess.check_output(["defaults", "export", domain, "-"]))
        assert {key: kept.get(key) for key in ("agentProviders", *settings)} == {"agentProviders": ["claude"], **settings}, f"{old}: {kept}"
        assert not list(app.parent.glob(".arrive.*"))
        print(f"PASS  the real {old} updates to {new}: Arrive {first[0]} quit, {now[0]} is the only one open, {len(settings)} settings and Claude are kept", flush=True)
        # An empty Mac again.
        subprocess.run(["pkill", "-x", "Arrive"], check=True)
        until(lambda: not pids(), 20, "It doesn't quit")
        shutil.rmtree(app)
        shutil.rmtree(data)
        claude.unlink()
        subprocess.run(["defaults", "delete", domain], check=True)
    assert not (root / "elsewhere").exists(), (root / "elsewhere").read_text()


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
    if sys.argv[1:2] == ["--public"]:
        public(Path(sys.argv[2]).resolve())
        raise SystemExit(0)
    only = sys.argv[1] if len(sys.argv) > 1 else ""
    chosen = [c for c in cases if only in c[0]]
    with tempfile.TemporaryDirectory() as folder, ThreadPoolExecutor(5) as pool:
        compiled = program(Path(folder))
        library(Path(folder))
        failed = 0
        for ok, line in pool.map(result, [(i, c, compiled) for i, c in enumerate(chosen)]):
            failed += not ok
            print(line, flush=True)
    print(f"{len(chosen) - failed} of {len(chosen)} pass")
    raise SystemExit(1 if failed else 0)
