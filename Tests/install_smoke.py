#!/usr/bin/env python3
"""get.sh and install.sh on a stranger's Mac: a made-up home, and a server here in place of GitHub.

  Tests/install_smoke.py                       With a made-up app. Doesn't build Arrive, downloads nothing
  Tests/install_smoke.py --release FOLDER      Also with the real files of Scripts/make-release
  Tests/install_smoke.py --this-mac FOLDER     Really installs and removes. Only on GitHub's empty Macs
"""
import hashlib, http.server, json, os, plistlib, shutil, socket, subprocess, sys, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
GITHUB = "https://github.com/RahulAdyaa/arrive-app/"
TOOLS = ["swift", "swiftc", "xcode-select", "xcrun", "git", "python3", "clang", "make", "lipo", "strip"]
# Answers get.sh's question about the notch. Without the file "screen" there is one.
NOTCH = 'grep -q auxiliaryTopLeftArea <<<"$4" && {{ cat "{root}/screen" 2>/dev/null || echo notch; exit; }}\n'
folder = threading.Lock()  # The current folder belongs to the whole process.

# Runs a command with a terminal of its own, where the answers are waiting, and
# with this script's standard input. No answers: no terminal at all.
TERMINAL = """
import fcntl, os, pty, subprocess, sys, termios
if sys.argv[1]:
    ours, theirs = pty.openpty()
    fcntl.ioctl(theirs, termios.TIOCSCTTY, 0)
    os.write(ours, sys.argv[1].encode())
sys.exit(subprocess.run(sys.argv[2:]).returncode)
"""


def script(path, text):
    path.write_text("#!/bin/bash\n" + text)
    path.chmod(0o755)


class GitHub(http.server.ThreadingHTTPServer):
    """What is in the folder is in the latest release. Like GitHub, it answers with another address first."""
    def __init__(self, files):
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                name = self.path.rsplit("/", 1)[-1]
                file = files / name
                if not file.is_file() or not self.path.startswith(("/releases/latest/download/", "/files/")):
                    return self.send_error(404)
                if not self.path.startswith("/files/"):
                    self.send_response(302)
                    self.send_header("Location", f"http://127.0.0.1:{self.server.server_port}/files/{name}")
                    return self.end_headers()
                data = file.read_bytes()
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data[:len(data) // 2] if (files / "breaks-off").exists() else data)
            def log_message(self, *_): pass
        super().__init__(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.serve_forever, args=(.05,), daemon=True).start()


def curl(path, port, log):
    """The script has no switch for another address. This curl goes to our server instead."""
    script(path, f'''args=(); https=0
for a in "$@"; do case "$a" in
  --proto|--proto-redir) continue ;; =https) https=$((https + 1)); continue ;;
  {GITHUB}*) a="http://127.0.0.1:{port}/${{a#{GITHUB}}}" ;; http*) echo "$a" >> "{log}" ;; esac; args+=("$a"); done
[[ $https == 2 ]] || echo "not only https" >> "{log}"
exec /usr/bin/curl "${{args[@]}}"
''')


class Home:
    def __init__(self, release=None):
        self.release = release
        # The real app follows no links, and macOS calls /private/tmp by its link /tmp.
        self.root = Path(tempfile.mkdtemp(prefix="arrive in ", dir="/Users/Shared" if release else "/private/tmp"))
        self.home = self.root / "home"
        self.data = self.home / "Library/Application Support/Arrive"
        self.data.mkdir(parents=True)
        self.data.chmod(0o700)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.running = self.root / "running"
        self.running.touch()
        self.files = self.root / "files"
        self.files.mkdir()
        self.server = GitHub(self.files)
        curl(self.bin / "curl", self.server.server_port, self.root / "tools")
        # On a Mac without Apple's tools, these open Apple's installer.
        for tool in TOOLS:
            script(self.bin / tool, f'echo "{tool} $*" >> "{self.root}/tools"; exit 1\n')
        script(self.bin / "sleep", 'exec /bin/sleep .02\n')
        # Never sees or touches the real Arrive.
        script(self.bin / "pgrep", f'cut -d" " -f1 "{self.running}"\n')
        script(self.bin / "ps", f'grep "^$2 " "{self.running}" | cut -d" " -f2-\n')
        script(self.bin / "osascript", NOTCH.format(root=self.root) + f'[ -e "{self.root}/stubborn" ] && grep -q "^.*($(cat "{self.root}/stubborn")).*" <<<"$4" && exit 0; pid="$(sed -E "s/.*Identifier\\(([0-9]+)\\).*/\\1/" <<<"$4")"; kill -9 "$pid"; grep -v "^$pid " "{self.running}" > "{self.running}.new"; mv "{self.running}.new" "{self.running}"\n')
        self.socket = None
        if release:
            for name in ("Arrive.zip", "Arrive.zip.sha256"): shutil.copy(release / name, self.files)
            # The real way to quit, for a process that this test started. The
            # sandbox around the script would block it, so it happens out here.
            script(self.bin / "osascript", NOTCH.format(root=self.root) + f'printf "%s" "$4" > "{self.root}/ask.new"; mv "{self.root}/ask.new" "{self.root}/ask"; while [ -e "{self.root}/ask" ]; do sleep .1; done\n')
            threading.Thread(target=self.quitting, daemon=True).start()
            # Hidden and quiet, with settings of its own.
            script(self.bin / "open", f'"$1/Contents/MacOS/Arrive" -hasLaunched YES -notificationsOn NO -keepAwake NO -notchHidden YES >/dev/null 2>&1 & echo "$! $1/Contents/MacOS/Arrive" >> "{self.running}"\n')
            return
        (self.data / "hub.lock").touch()
        # An Arrive that starts has its socket. One is enough for all of them.
        self.opens = f'ln -f "{self.root}/socket" "{self.data}/hub.sock"'
        self.app(self.root / "template/Arrive.app")
        self.publish()
        self.repo = self.root / "a repo"
        (self.repo / "Scripts").mkdir(parents=True)
        for name in ("install.sh", "get.sh"): shutil.copy(REPO / name, self.repo)
        script(self.repo / "Scripts/build-app", f'mkdir -p "$2" && rm -rf "$2/Arrive.app.off" && cp -R "{self.root}/template/Arrive.app" "$2/Arrive.app.off"\n')
        script(self.bin / "open", f'echo "$1" >> "{self.root}/opened"; [ -e "{self.root}/broken" ] && case "$1" in "{self.home}"*) [ -e "{self.root}/similar" ] || [ -e "$1/old" ] || exit 0; [ -e "$1/old" ] || set -- "$1 Copy";; esac; {self.opens}; /bin/sleep 60 >/dev/null 2>&1 & echo "$! $1/Contents/MacOS/Arrive" >> "{self.running}"\n')
        script(self.bin / "codesign", f'[ ! -e "{self.root}/unsigned" ]\n')
        # Files in the root switch on one fault each.
        script(self.bin / "mv", f'''from="${{@: -2:1}}" to="${{@: -1}}"
[[ -e "{self.root}/no-aside" && "$to" == *.app.old ]] && exit 1
[[ -e "{self.root}/no-back" && "$from" == *.app.old ]] && exit 1
/bin/mv "$@" || exit 1
if [[ -e "{self.root}/hangup" && "$to" == *.app.old ]]; then kill -HUP $PPID; fi
''')
        self.socket = socket.socket(socket.AF_UNIX)
        with folder:
            before = os.getcwd()
            os.chdir(self.root)
            self.socket.bind("socket")
            os.chdir(before)

    def quitting(self):
        ask = self.root / "ask"
        while self.root.exists():
            time.sleep(.05)
            if not ask.exists(): continue
            pid, *path = self.running.read_text().split()
            if f"Identifier({pid})" in ask.read_text():
                subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", "-e", ask.read_text()], stdout=subprocess.DEVNULL)
                for _ in range(50):
                    if subprocess.run(["kill", "-0", pid], stderr=subprocess.DEVNULL).returncode: self.running.write_text(""); break
                    time.sleep(.1)
            ask.unlink()

    def app(self, path, id="local.rahuladyaa.Arrive"):
        (path / "Contents/MacOS").mkdir(parents=True)
        (path / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": id}))
        script(path / "Contents/MacOS/Arrive", f'echo "$1" >> "{self.root}/calls"\n')
        script(path / "Contents/MacOS/arrivectl", "")
        return path

    def publish(self):
        data = self.files / "Arrive.zip"
        subprocess.run(["ditto", "-c", "-k", "--keepParent", self.root / "template/Arrive.app", data], check=True)
        (self.files / "Arrive.zip.sha256").write_text(hashlib.sha256(data.read_bytes()).hexdigest() + "  Arrive.zip\n")

    def start_script(self, command, answers, stdin=None, **extra):
        env = {"HOME": str(self.home), "TMPDIR": str(self.root), "PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin", **extra}
        if self.release:
            # HOME alone doesn't move a Mac app's home. Nothing may write to the real one.
            env.update(CFFIXED_USER_HOME=str(self.home), ARRIVE_HOME=str(self.data), ARRIVE_DEFAULTS_SUITE="ArriveSmoke-" + self.root.name[-8:])
            command = ["/usr/bin/sandbox-exec", "-p", f'(version 1)(allow default)(deny file-write* (subpath "{Path.home()}"))', *command]
        done = subprocess.run([sys.executable, "-c", TERMINAL, answers, *map(str, command)], stdin=stdin or subprocess.DEVNULL, env=env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=90, start_new_session=True)
        self.output = done.stdout
        return done.returncode

    def run(self, *arguments, answers="", **extra):
        """./install.sh"""
        script(self.bin / "xcode-select", "echo /Library/Developer/CommandLineTools\n") if not (self.root / "mac").exists() else None
        if not (self.root / "mac").exists(): self.mac(None, 26)
        return self.start_script([self.repo / "install.sh", *arguments], answers, **extra)

    def get(self, *arguments, answers="", **extra):
        """curl … | bash"""
        with open(REPO / "get.sh") as source:
            return self.start_script(["/bin/bash", "-s", "--", *arguments], answers, source, **extra)

    def mac(self, macos, tools):
        """This Mac's macOS and, if any, the version of Apple's tools on it."""
        (self.root / "mac").touch()
        if macos: script(self.bin / "sw_vers", f'echo {macos}\n')
        script(self.bin / "xcode-select", f'[ "$1" = --install ] && touch "{self.root}/offered"; ' +
               ("echo /Library/Developer/CommandLineTools\n" if tools else "exit 2\n"))
        script(self.bin / "swift", f'echo "Apple Swift version {6 if tools == 26 else 5}.1"\n')
        script(self.bin / "xcrun", f'echo {tools}.0\n')

    def tools(self):
        """Developer tools and other addresses that get.sh called. There must be none."""
        return (self.root / "tools").read_text() if (self.root / "tools").exists() else ""

    def leftovers(self):
        return [p.name for place in (self.root, self.home / "Applications") if place.exists()
                for p in place.iterdir() if p.name.startswith((".arrive.", "arrive."))]

    def start(self, app):
        subprocess.run([str(self.bin / "open"), str(app)], check=True)

    def link(self, app):
        (self.data / "arrivectl").symlink_to(app / "Contents/MacOS/arrivectl")

    def close(self):
        for line in self.running.read_text().splitlines():
            subprocess.run(["kill", "-9", line.split()[0]], stderr=subprocess.DEVNULL)
        if self.release: subprocess.run(["defaults", "delete", "ArriveSmoke-" + self.root.name[-8:]], stderr=subprocess.DEVNULL)
        if self.socket: self.socket.close()
        self.server.shutdown()
        self.server.server_close()
        shutil.rmtree(self.root, ignore_errors=True)


cases = []


def case(name, body, release=None):
    cases.append((name, body, release))


def result(item):
    name, body, release = item
    home = Home(release)
    try:
        try: ok, why = body(home), ""
        except Exception as error: ok, why = False, repr(error)
        return ok, ("PASS  " if ok else "FAIL  ") + name + ("" if ok else f"\n{getattr(home, 'output', '')}\n{why} {home.tools()}")
    finally:
        home.close()


# Stays open until the script ends, like Arrive after a click on Update.
STARTER = r"""
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
int main(int count, char **words) {
    printf("%d\n", getpid());
    fflush(stdout);
    setenv("LIST", words[1], 1);
    return system("/bin/bash \"$LIST\"") != 0;
}
"""


def sees_its_starter(h):
    """Update in the app: the script is a child of the Arrive that it has to
    quit. The other cases replace pgrep, so this one asks the real one. The
    app has another name here, or the Arrive of this Mac would be listed too."""
    name = "Try" + h.root.name[-8:]
    app = h.root / (name + ".app")
    program = app / "Contents/MacOS" / name
    program.parent.mkdir(parents=True)
    subprocess.run(["cc", "-o", program, "-x", "c", "-"], input=STARTER, text=True, check=True)
    text = (REPO / "get.sh").read_text()
    lines = text[text.index("running() {"):]
    (h.root / "list").write_text(lines[:lines.index("\n}\n") + 3].replace("Arrive", name) + "running\n")
    done = subprocess.run([program, h.root / "list"], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
    h.output = f"{done.stdout}{done.stderr}It ended with {done.returncode}, and {app} should be listed."
    if done.returncode != 0 or not done.stdout: return False
    pid, *found = done.stdout.splitlines()
    return found == [f"{pid} {app}"]


def odd_folder(h):
    h.app(h.home / "Applications/Arrive.app")
    precious = h.home / "Documents"
    precious.mkdir()
    (precious / "hub.lock").touch()
    code = h.run("--uninstall", answers="y\n", ARRIVE_HOME=str(precious))
    return code != 0 and precious.exists() and h.data.exists() and (h.home / "Applications/Arrive.app").exists()


def linked_folder(h):
    h.app(h.home / "Applications/Arrive.app")
    real = h.home / "elsewhere"
    h.data.rename(real)
    h.data.symlink_to(real)
    h.run("--uninstall", answers="y\n")
    return real.exists() and (real / "hub.lock").exists()


def foreign_folder(h):
    h.app(h.home / "Applications/Arrive.app")
    (h.data / "hub.lock").unlink()
    (h.data / "novel.txt").touch()
    h.run("--uninstall", answers="y\n")
    return (h.data / "novel.txt").exists()


def clean(h):
    h.app(h.home / "Applications/Arrive.app")
    (h.home / "Applications/Other.app").mkdir()
    code = h.run("--uninstall", answers="y\n")
    return code == 0 and not h.data.exists() and not (h.home / "Applications/Arrive.app").exists() \
        and (h.home / "Applications/Other.app").exists() and (h.home / "Library/Application Support").exists()


def other_open(h):
    h.app(h.home / "Applications/Arrive.app")
    h.start(h.app(h.root / "dist/Arrive.app"))
    code = h.run("--uninstall", answers="y\n")
    return code == 0 and h.data.exists() and (h.root / "dist/Arrive.app").exists() and not (h.root / "calls").exists()


def replace(h):
    old = h.app(h.root / "dist/Arrive.app")
    h.start(old)
    h.link(old)
    code = h.run(answers="y\n")
    new = h.home / "Applications/Arrive.app"
    return code == 0 and new.exists() and not old.exists() and (h.root / "dist/Arrive.app.off").exists() \
        and os.readlink(h.data / "arrivectl") == str(new / "Contents/MacOS/arrivectl")


def replace_no(h):
    old = h.app(h.root / "dist/Arrive.app")
    h.start(old)
    code = h.run(answers="n\n")
    return code == 1 and old.exists() and not (h.home / "Applications/Arrive.app").exists() and h.running.read_text().count("dist") == 1


def replace_fails(h):
    old = h.app(h.root / "dist/Arrive.app")
    h.start(old)
    h.link(old)
    (h.root / "broken").touch()
    code = h.run(answers="y\n")
    return code != 0 and old.exists() and not (h.home / "Applications/Arrive.app").exists() \
        and str(old) in h.running.read_text() and str(old) in os.readlink(h.data / "arrivectl")


def chrome(h):
    old = h.app(h.root / "dist/Arrive.app")
    h.start(old)
    hosts = h.home / "Library/Application Support/Google/Chrome/NativeMessagingHosts"
    hosts.mkdir(parents=True)
    (hosts / "local.arrive.media.json").write_text('{"path": "%s/Contents/MacOS/ArriveMediaHost"}' % old)
    code = h.run(answers="y\n")
    path = json.loads((hosts / "local.arrive.media.json").read_text())["path"]
    moved = path == str(h.home / "Applications/Arrive.app/Contents/MacOS/ArriveMediaHost")
    return code == 0 and moved and not old.exists() and h.run("--uninstall") == 0 and not (hosts / "local.arrive.media.json").exists()


def names(h):
    """Marks the installed app as the old one."""
    app = h.app(h.home / "Applications/Arrive.app")
    (app / "old").touch()
    return app


def hangup(h):
    app = names(h)
    (h.root / "hangup").touch()
    h.run()
    return (app / "Contents/MacOS/Arrive").exists()


def no_back(h):
    app = names(h)
    h.start(app)
    (h.root / "broken").touch()
    (h.root / "no-back").touch()
    code = h.run()
    kept = list((h.home / "Applications").glob(".arrive.*/Arrive.app.old/old"))
    return code != 0 and len(kept) == 1 and str(kept[0].parent) in h.output


def no_aside(h):
    app = names(h)
    h.start(app)
    (h.root / "no-aside").touch()
    code = h.run()
    return code != 0 and (app / "old").exists() and str(app) in h.running.read_text()


def one_stays(h):
    app = names(h)
    h.start(app)
    h.start(h.app(h.root / "dist/Arrive.app"))
    (h.root / "stubborn").write_text(h.running.read_text().splitlines()[1].split()[0])
    code = h.run(answers="y\n")
    return code != 0 and (app / "old").exists() and h.running.read_text().count(str(app)) == 1


def similar_name(h):
    """Only an app whose path begins like the new one opens: not a start."""
    (h.root / "broken").touch()
    (h.root / "similar").touch()
    return h.run() != 0


def too_old_to_build(tools):
    """Apple's version 26 tools don't run there, so don't offer them."""
    def body(h):
        h.mac("15.5", tools)
        code = h.run(answers="y\n")
        return code == 1 and "macOS 15.6 or later" in h.output and "15.5" in h.output \
            and "Update macOS" in h.output and not (h.root / "offered").exists()
    return body


def new_enough(h):
    h.mac("15.6.1", None)
    return h.run(answers="y\n") == 1 and (h.root / "offered").exists() and "Update macOS" not in h.output


def old_tools(h):
    h.mac("26.0", 16)
    return h.run() == 1 and "Software Update" in h.output and "Update macOS" not in h.output


case("macOS 15.5 without tools says what building needs", too_old_to_build(None))
case("macOS 15.5 with old tools says the same", too_old_to_build(16))
case("macOS 15.6 is offered the tools", new_enough)
case("a newer macOS with old tools updates only those", old_tools)
case("closing the Terminal during the swap leaves an app", hangup)
case("an old copy that can't go back is kept and named", no_back)
case("an app that can't be moved aside opens again", no_aside)
case("the first one opens again if the second doesn't quit", one_stays)
case("a similar path doesn't count as started", similar_name)
case("uninstall stops at an unusual ARRIVE_HOME", odd_folder)
case("uninstall never follows a linked data folder", linked_folder)
case("uninstall leaves a folder that isn't Arrive's", foreign_folder)
case("uninstall removes only the app and its data", clean)
case("uninstall keeps data that another open Arrive uses", other_open)
case("replacing another Arrive leaves one with the real name", replace)
case("no means nothing changes", replace_no)
case("a new one that doesn't start brings the other back", replace_fails)
case("Chrome calls the new app, and nothing after uninstalling", chrome)


# The one line. The same functions, with a download instead of a build.

def new_app(h):
    return h.home / "Applications/Arrive.app"


def nothing_changed(h, code):
    return code != 0 and "Nothing was changed" in h.output and not h.tools() and not h.leftovers()


def first_time(h):
    code = h.get("--command")
    return code == 0 and "Done." in h.output and str(new_app(h)) in h.running.read_text() and not h.tools() and not h.leftovers() \
        and os.readlink(h.home / ".local/bin/arrivectl").startswith(str(new_app(h)))


def update(h):
    app = names(h)
    h.start(app)
    before = h.running.read_text()
    code = h.get()
    return code == 0 and app.exists() and not (app / "old").exists() and h.running.read_text() != before \
        and h.running.read_text().count("\n") == 1 and not h.tools() and not h.leftovers()


def bad_download(change, says):
    """Nothing is touched, and the old one doesn't even quit."""
    def body(h):
        app = names(h)
        h.start(app)
        before = h.running.read_text()
        change(h)
        return nothing_changed(h, h.get()) and says in h.output and (app / "old").exists() and h.running.read_text() == before
    return body


def ends_with(change, code, says):
    """The app only hears a number, and tells the person what it means."""
    def body(h):
        app = names(h)
        h.start(app)
        before = h.running.read_text()
        change(h)
        found = h.get()
        h.output += f"\nIt ended with {found}"
        return found == code and says in h.output and (app / "old").exists() and h.running.read_text() == before and not h.leftovers()
    return body


def disk(megabytes):
    return lambda h: script(h.bin / "df", f"echo Filesystem; echo /dev/disk1 9 9 {megabytes} 9% /\n")


def fills_up(h):
    """Enough at first, and then somebody else fills it."""
    script(h.bin / "df", f'n="$(cat "{h.root}/asked" 2>/dev/null)"; echo "x$n" > "{h.root}/asked"; [ "${{#n}}" -ge 2 ] && free=3 || free=900; echo "/dev/disk1 9 9 $free 9% /"\n')
    script(h.bin / "ditto", '[ "$1" = -x ] && exec /usr/bin/ditto "$@"; exit 1\n')


def broken_start(h):
    app = names(h)
    h.start(app)
    (h.root / "broken").touch()
    return h.get() == 14 and str(app) in h.running.read_text()


def slow_start(h):
    """Half a minute is allowed. The made-up sleep only counts."""
    script(h.bin / "sleep", f'echo >> "{h.root}/waited"; exec /bin/sleep .02\n')
    script(h.bin / "open", f'( while [ "$(wc -l < "{h.root}/waited" 2>/dev/null || echo 0)" -lt 100 ]; do /bin/sleep .02; done; {h.opens}; /bin/sleep 60 & echo "$! $1/Contents/MacOS/Arrive" >> "{h.running}" ) >/dev/null 2>&1 &\n')
    return h.get() == 0


def crashes_late(h):
    """The one before crashed too, and its socket is still there."""
    app = names(h)
    subprocess.run(["ln", h.root / "socket", h.data / "hub.sock"], check=True)
    script(h.bin / "open", f'[ -e "$1/old" ] || {{ /bin/sleep 5 >/dev/null 2>&1 & echo "$! $1/Contents/MacOS/Arrive" >> "{h.running}"; }}\n')
    return h.get() == 14 and (app / "old").exists()


def opens_late(h):
    """macOS sometimes only says that it opened it."""
    text = (h.bin / "open").read_text().split("\n", 1)[1]
    script(h.bin / "open", f'[ -e "{h.root}/tried" ] || {{ touch "{h.root}/tried"; exit 0; }}\n' + text)
    return h.get() == 0


def unknown_disk(h):
    script(h.bin / "df", "exit 1\n")
    return h.get() == 0


def from_the_app(h, app):
    """As after a click: the script is the one inside the app."""
    (app / "Contents/Resources").mkdir(exist_ok=True)
    shutil.copy(REPO / "get.sh", app / "Contents/Resources")
    return h.start_script(["/bin/bash", app / "Contents/Resources/get.sh"], "")


def click_beside_another(h):
    """Another copy is open or has the agents. Nobody can answer a question
    after a click, so there is none: the clicked one is updated."""
    app, other = names(h), h.app(h.root / "dist/Arrive.app")
    h.start(app)
    h.link(other)
    return from_the_app(h, app) == 0 and not (app / "old").exists() and other.exists() \
        and os.readlink(h.data / "arrivectl") == str(app / "Contents/MacOS/arrivectl")


def click_without_rights(h):
    app = names(h)
    h.start(app)
    before = h.running.read_text()
    app.parent.chmod(0o555)
    try: code = from_the_app(h, app)
    finally: app.parent.chmod(0o755)
    return code == 15 and (app / "old").exists() and h.running.read_text() == before


def proxy(h):
    """An office network. The app finds GitHub through it, so the script must too."""
    script(h.bin / "scutil", 'printf "<dictionary> {\\n  HTTPSEnable : 1\\n  HTTPSPort : 8080\\n  HTTPSProxy : proxy.example\\n}\\n"\n')
    text = (h.bin / "curl").read_text()
    script(h.bin / "curl", f'echo "$https_proxy" >> "{h.root}/proxies"\n' + text.split("\n", 1)[1].replace("exec /usr/bin/curl", "https_proxy= exec /usr/bin/curl"))
    return h.get() == 0 and set((h.root / "proxies").read_text().split()) == {"http://proxy.example:8080"}


def damaged(h):
    data = bytearray((h.files / "Arrive.zip").read_bytes())
    data[len(data) // 2] ^= 1
    (h.files / "Arrive.zip").write_bytes(data)


def other_id(h):
    shutil.rmtree(h.root / "template")
    h.app(h.root / "template/Arrive.app", "com.example.other")
    h.publish()


def wrong_chip(h):
    script(h.root / "template/Arrive.app/Contents/MacOS/arrivectl", "exit 126\n")
    h.publish()


def no_network(h):
    h.server.shutdown()
    h.server.server_close()


def get_fails_to_start(h):
    app = names(h)
    h.start(app)
    (h.root / "broken").touch()
    code = h.get()
    return code != 0 and "the old one is back" in h.output and (app / "old").exists() and str(app) in h.running.read_text() and not h.leftovers()


def get_removes(h):
    h.start(h.app(new_app(h)))
    code = h.get("--uninstall", answers="y\n")
    return code == 0 and not new_app(h).exists() and not h.data.exists() and not h.running.read_text() \
        and (h.root / "calls").read_text().split() == ["--disconnect-agents", "--erase-settings"] and not h.tools()


def get_removes_alone(h):
    """Nobody to ask: the app goes, the settings stay."""
    h.app(new_app(h))
    return h.get("--uninstall") == 0 and not new_app(h).exists() and h.data.exists() and "so: no" in h.output


def get_replaces(answers):
    def body(h):
        hosts = h.home / "Library/Application Support/Google/Chrome/NativeMessagingHosts"
        hosts.mkdir(parents=True)
        old = h.app(h.root / "dist/Arrive.app")
        entry = {"name": "local.arrive.media", "path": f"{old}/Contents/MacOS/ArriveMediaHost", "type": "stdio", "allowed_origins": ["chrome-extension://x/"]}
        file = hosts / "local.arrive.media.json"
        file.write_text(json.dumps(entry))
        h.start(old)
        code = h.get(answers=answers)
        if not answers:
            return code == 1 and old.exists() and not new_app(h).exists() and json.loads(file.read_text()) == entry
        entry["path"] = str(new_app(h) / "Contents/MacOS/ArriveMediaHost")
        return code == 0 and not old.exists() and json.loads(file.read_text()) == entry and file.stat().st_mode & 0o777 == 0o600 \
            and os.listdir(hosts) == [file.name] and not h.tools()
    return body


def cut_off(h):
    """Every length of the last lines, and many before."""
    text = (REPO / "get.sh").read_bytes()
    script(h.bin / "uname", f'touch "{h.root}/ran"; echo Darwin\n')
    last = text.rstrip().rfind(b"\n") + 1
    # Only the final line break may be missing.
    ends = [*range(0, last, 701), *range(last - 40, len(text) - 1)]
    env = {"HOME": str(h.home), "PATH": f"{h.bin}:/usr/bin:/bin"}
    for end in ends:
        done = subprocess.run(["/bin/bash"], input=text[:end], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if (h.root / "ran").exists():
            h.output = f"Ran when cut at {end} of {len(text)}: {done.stdout}"
            return False
    return not new_app(h).exists()


def old_mac(h):
    script(h.bin / "sw_vers", "echo 13.7\n")
    return h.get() != 0 and "macOS 14 or later" in h.output


def no_notch(h):
    (h.root / "screen").write_text("none\n")
    return nothing_changed(h, h.get()) and "open its lid" in h.output and not new_app(h).exists()


def build_no_notch(h):
    (h.root / "screen").write_text("none\n")
    return h.run() != 0 and "open its lid" in h.output and not new_app(h).exists()


def intel(h):
    script(h.bin / "sysctl", "exit 1\n")
    return nothing_changed(h, h.get()) and "Intel chip" in h.output and not new_app(h).exists()


def closed_lid(h):
    """Who has Arrive already can update and remove it."""
    (h.root / "screen").write_text("none\n")
    return update(h) and h.get("--uninstall") == 0


def cannot_say(h):
    (h.root / "screen").write_text("")
    return first_time(h)


case("one line: a Mac without a notch", no_notch)
case("install.sh: a Mac without a notch", build_no_notch)
case("one line: an Intel Mac", intel)
case("one line: updating with the lid closed", closed_lid)
case("one line: a Mac that can't say if it has a notch", cannot_say)
case("one line: first install, with no developer tools", first_time)
case("one line: run again, it updates", update)
case("one line: damaged zip", bad_download(damaged, "damaged"))
case("one line: wrong sum", bad_download(lambda h: (h.files / "Arrive.zip.sha256").write_text("0" * 64 + "  Arrive.zip\n"), "damaged"))
case("one line: the sum is no sum", bad_download(lambda h: (h.files / "Arrive.zip.sha256").write_text("<html>\n"), "damaged"))
case("one line: the download breaks off", bad_download(lambda h: (h.files / "breaks-off").touch(), "internet connection"))
case("one line: signature doesn't fit", bad_download(lambda h: (h.root / "unsigned").touch(), "damaged"))
case("one line: another app in the zip", bad_download(other_id, "damaged"))
case("one line: doesn't run on this Mac", bad_download(wrong_chip, "doesn't run on this Mac"))
case("one line: no network", bad_download(no_network, "internet connection"))
case("one line: no release yet", bad_download(lambda h: (h.files / "Arrive.zip.sha256").unlink(), "no finished Arrive"))
case("one line: a new one that doesn't start brings the old one back", get_fails_to_start)
case("one line: uninstall", get_removes)
case("one line: uninstall without a terminal keeps the settings", get_removes_alone)
case("one line: replaces another Arrive after a yes, also in Chrome", get_replaces("y\n"))
case("one line: without a terminal the answer is no", get_replaces(""))
case("Update in the app: the script sees the Arrive that started it", sees_its_starter)
case("the app hears: no internet", ends_with(no_network, 10, "internet connection"))
case("the app hears: the download breaks off", ends_with(lambda h: (h.files / "breaks-off").touch(), 10, "internet connection"))
case("the app hears: GitHub has trouble", ends_with(lambda h: (h.files / "Arrive.zip").unlink(), 11, "no finished Arrive"))
case("the app hears: damaged", ends_with(damaged, 11, "damaged"))
case("the app hears: the disk is full", ends_with(disk(40), 12, "40 MB"))
case("the app hears: the disk fills up", ends_with(fills_up, 12, "Nothing was changed"))
case("the app hears: another reason", ends_with(wrong_chip, 1, "doesn't run on this Mac"))
case("the app hears: Arrive didn't quit", ends_with(lambda h: (h.root / "stubborn").write_text(h.running.read_text().split()[0]), 13, "didn't quit"))
case("the app hears: the new one didn't start", broken_start)
case("the app hears: no right to change the folder", click_without_rights)
case("a slow Mac has half a minute to start it", slow_start)
case("a new one that crashes late, after one that crashed", crashes_late)
case("macOS doesn't open it the first time", opens_late)
case("a disk that doesn't say how full it is", unknown_disk)
case("a click updates the clicked one, also beside another", click_beside_another)
case("an office network with a proxy", proxy)
case("one line: cut off anywhere, it does nothing", cut_off)
case("one line: macOS 13", old_mac)


# The real files.

def flags(path):
    return subprocess.run(["xattr", "-r", path], stdout=subprocess.PIPE, text=True).stdout


def real(h):
    app = new_app(h)
    if h.get() != 0: return False
    first = h.running.read_text()
    print("      flags on the installed app:", sorted({l.rsplit(": ", 1)[-1] for l in flags(app).splitlines()}) or "none", flush=True)
    if "quarantine" in flags(app): return False
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    if h.get() != 0 or h.running.read_text() == first or h.running.read_text().count("\n") != 1: return False
    return h.get("--uninstall", answers="y\n") == 0 and not app.exists() and not h.data.exists() and not h.tools() and not h.leftovers()


def this_mac(files):
    """The person's real folders and the real open. For GitHub's empty Macs."""
    if os.environ.get("GITHUB_ACTIONS") != "true": raise SystemExit("--this-mac installs for real. It runs only on GitHub.")
    app, data = Path.home() / "Applications/Arrive.app", Path.home() / "Library/Application Support/Arrive"
    if app.exists() or data.exists() or Path("/Applications/Arrive.app").exists(): raise SystemExit("There is already an Arrive.")
    root = Path(tempfile.mkdtemp())
    server = GitHub(files)
    curl(root / "curl", server.server_port, root / "log")
    env = {**os.environ, "PATH": f"{root}:/usr/bin:/bin:/usr/sbin:/sbin"}
    with open(REPO / "get.sh") as source:
        refused = subprocess.run(["/bin/bash"], stdin=source, env=env, stdout=subprocess.PIPE, text=True, stderr=subprocess.STDOUT)
    print(refused.stdout)
    assert refused.returncode and "with a notch" in refused.stdout and not app.exists(), "GitHub's Macs have no notch"
    env["ARRIVE_ANY_MAC"] = "1"

    def get(*arguments):
        with open(REPO / "get.sh") as source:
            subprocess.run(["/bin/bash", "-s", "--", *arguments], stdin=source, env=env, check=True, timeout=180)
    get()
    assert "quarantine" not in flags(app)
    first = subprocess.check_output(["pgrep", "-x", "Arrive"])
    get()
    time.sleep(10)
    second = subprocess.check_output(["pgrep", "-x", "Arrive"])
    assert second != first
    # Update in the app: Arrive stays open and is the script's parent, so the
    # script has to find it, quit it and live on, although macOS cleans up
    # after an app that quits.
    subprocess.run(["pkill", "-x", "Arrive"], check=True)
    while subprocess.run(["pgrep", "-x", "Arrive"], stdout=subprocess.DEVNULL).returncode == 0: time.sleep(.2)
    log = data / "update.log"
    subprocess.run(["open", "--env", "PATH=" + env["PATH"], app, "--args", "--update-now"], check=True)
    for _ in range(120):
        time.sleep(1)
        if log.exists() and "Done." in log.read_text(): break
    print(log.read_text() if log.exists() else "No log")
    assert "Done." in log.read_text(), "The update didn't finish"
    assert "Quitting the open Arrive" in log.read_text(), "It didn't see the Arrive that started it"
    third = subprocess.check_output(["pgrep", "-x", "Arrive"])
    assert third != second and third.count(b"\n") == 1
    get("--uninstall")
    assert not app.exists() and subprocess.run(["pgrep", "-x", "Arrive"]).returncode == 1
    assert not (root / "log").exists(), (root / "log").read_text()
    print("PASS  installed, updated and removed on this Mac")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--this-mac"]:
        this_mac(Path(sys.argv[2]).resolve())
        raise SystemExit(0)
    if sys.argv[1:2] == ["--release"]:
        case("the real files: install, update, uninstall", real, Path(sys.argv[2]).resolve())
    failed = 0
    with ThreadPoolExecutor(18) as pool:
        for ok, line in pool.map(result, cases):
            failed += not ok
            print(line, flush=True)
    print(f"{len(cases) - failed} of {len(cases)} pass")
    raise SystemExit(1 if failed else 0)
