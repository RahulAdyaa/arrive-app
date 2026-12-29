"""Exercise the signed app and bundled CLI in an isolated local profile on a Mac."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import uuid

output = Path(os.environ.get("ARRIVE_BUILD_DIR", Path(__file__).resolve().parents[1] / "dist"))
# Test builds are called Arrive.app.off, so that macOS never opens one by itself.
bundle = output.resolve() / "Arrive.app"
contents = (bundle if bundle.exists() else bundle.with_name("Arrive.app.off")) / "Contents"
bin_dir = contents / "MacOS"
cli, app = bin_dir / "arrivectl", bin_dir / "Arrive"
adapter = "MediaRemoteAdapter"
vendor = Path(__file__).resolve().parents[1] / "ThirdParty" / adapter
guard = bin_dir / "ArriveNowPlaying"
script = contents / "Resources/mediaremote-adapter.pl"
framework = contents / "Frameworks" / (adapter + ".framework")


def check_adapter():
    # Update in the app runs the script that is tested here.
    assert (contents / "Resources/get.sh").read_bytes() == (Path(__file__).resolve().parents[1] / "get.sh").read_bytes()
    for binary in (guard, framework):
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", binary], check=True)
    assert script.read_bytes() == (vendor / "bin" / script.name).read_bytes()
    license_text = (vendor / "LICENSE").read_bytes()
    assert (contents / "Resources/MediaRemoteAdapter-LICENSE.txt").read_bytes() == license_text
    assert license_text in (vendor.parents[1] / "README.md").read_bytes()
    assert not list(contents.rglob("MediaRemoteAdapterTestClient"))
    symbols = subprocess.check_output(["xcrun", "nm", "-gU", framework / adapter])
    exported = {line.split()[-1] for line in symbols.splitlines() if b" _adapter_" in line}
    assert exported == {b"_adapter_" + name + suffix
                        for name in (b"get", b"send", b"stream") for suffix in (b"", b"_env")}


def adapter_owner():
    # No metadata, application defaults, player commands or audio capture.
    stream = subprocess.Popen([guard, script, framework, "stream"], stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"})
    try:
        for _ in range(80):
            if stream.poll() is not None:
                raise RuntimeError("Guard exited during startup")
            child = subprocess.run(["/usr/bin/pgrep", "-P", str(stream.pid), "-x", "perl"],
                                   stdout=subprocess.PIPE)
            if child.returncode == 0:
                print(stream.pid, int(child.stdout), flush=True)
                break
            time.sleep(.025)
        else:
            raise RuntimeError("No adapter child")
        if sys.stdin.buffer.read(1) == b"w":
            stream.wait(timeout=3)
    finally:
        if stream.poll() is None:
            stream.terminate()
        stream.wait(timeout=3)


def present(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def adapter_lifecycle():
    for mode in ("quit", "owner killed", "adapter stopped"):
        with subprocess.Popen([sys.executable, __file__, "--adapter-owner"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as owner:
            try:
                supervisor, perl = map(int, owner.stdout.readline().split())
                time.sleep(.6)
                assert present(supervisor) and present(perl)
                if mode == "owner killed":
                    owner.kill()
                elif mode == "adapter stopped":
                    # Only signal the Perl child of this disposable supervisor.
                    assert int(subprocess.check_output(
                        ["/usr/bin/pgrep", "-P", str(supervisor), "-x", "perl"])) == perl
                    os.kill(perl, signal.SIGKILL)
                    owner.stdin.write(b"w")
            finally:
                owner.stdin.close()
                owner.wait(timeout=5)
            assert owner.returncode == (-signal.SIGKILL if mode == "owner killed" else 0)
        for _ in range(100):
            if not present(supervisor) and not present(perl):
                break
            time.sleep(.02)
        else:
            raise RuntimeError("Now Playing helper remained after " + mode)
        print("PASS — Now Playing cleanup after", mode)


if sys.argv[1:] == ["--adapter-owner"]:
    adapter_owner()
    raise SystemExit(0)
check_adapter()
if sys.argv[1:] == ["--now-playing"]:
    adapter_lifecycle()
    raise SystemExit(0)


def start(profile, env):
    old = (profile / "hub.sock").stat().st_ino if (profile / "hub.sock").is_socket() else None
    proc = subprocess.Popen([app, "-hasLaunched", "YES", "-notificationsOn", "NO",
                             "-keepAwake", "NO", "-notchHidden", "YES"], env=env)
    for _ in range(100):
        if proc.poll() is not None:
            raise RuntimeError("App did not start")
        if (profile / "hub.sock").is_socket() and (profile / "hub.sock").stat().st_ino != old:
            return proc
        time.sleep(.05)
    proc.terminate()
    proc.wait(timeout=5)
    raise RuntimeError("Missing receiver socket")


def publish(env, frame):
    result = subprocess.run([cli, "publish", "demo"], env=env, capture_output=True,
                            input=json.dumps(frame).encode() + b"\n", check=True, timeout=4)
    return json.loads(result.stdout)["result"]


with tempfile.TemporaryDirectory(prefix="arrive-smoke-", dir="/private/tmp") as tmp:
    profile = Path(tmp)
    env = dict(os.environ, ARRIVE_HOME=tmp, ARRIVE_DEFAULTS_SUITE="ArriveSmoke-" + uuid.uuid4().hex)
    # These entry points must never open Keychain or start a network request.
    media = bin_dir / "ArriveMediaHost"
    wrong_origin = subprocess.run([media, "chrome-extension://invalid/"], env=env, input=b"",
                                  capture_output=True, timeout=4)
    assert wrong_origin.returncode != 0 and not wrong_origin.stdout
    assert not (profile / "media-v1.key").exists()
    actions = bin_dir / "ArriveActions"
    usage = subprocess.run([actions, "--help"], env=env, capture_output=True, check=True, timeout=4)
    assert b"OWNER/REPO RUN_ID" in usage.stdout
    assert b"--public" in usage.stdout and b"75 seconds" in usage.stdout and b"two hours" in usage.stdout
    invalid = subprocess.run([actions, "--public", "owner/repo", "bad-id"],
                             env=env, capture_output=True, timeout=4)
    assert invalid.returncode == 64 and b"bad-id" not in invalid.stderr
    hub = start(profile, env)
    try:
        assert not (profile / "med.sock").exists(), "Music must be off in a fresh profile"
        subprocess.run([cli, "pair", "demo"], env=env, check=True, timeout=3)
        stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        frame = dict(v=1, type="activity", source="demo", id=str(uuid.uuid4()), seq=1,
                     title="Build", state="running", startedAt=stamp, updatedAt=stamp,
                     eta=None, action=None, progress=0.5)
        assert publish(env, frame) == "applied"
        assert publish(env, frame) == "ignored"
        frame.update(seq=2, state="succeeded", progress=1)
        assert publish(env, frame) == "applied"
        frame.update(seq=3, state="running")
        assert publish(env, frame) == "ignored"
        assert subprocess.run([cli, "run", "/usr/bin/false"], env=env).returncode == 1
        child = subprocess.Popen([cli, "run", "/bin/sleep", "2"], env=env)
        time.sleep(.2)
        hub.send_signal(signal.SIGKILL)
        hub.wait(timeout=3)
        assert child.wait(timeout=4) == 0
        # Startup must reclaim the old socket even with no graceful shutdown.
        hub = start(profile, env)
        for _ in range(50):
            try:
                assert publish(env, frame) == "applied"
                break
            except subprocess.CalledProcessError:
                time.sleep(.05)
        else:
            raise RuntimeError("Receiver failed to restart after crash")
        assert publish(env, frame) == "ignored"
        print("PASS — signed app, Actions helper usage, publish, replay, terminal state, failure, crash and restart")
    finally:
        if hub.poll() is None:
            hub.terminate()
            hub.wait(timeout=4)
