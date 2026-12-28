#!/usr/bin/env python3
"""Run with python3 Tests/CLI/test_cli.py [path/to/arrivectl]."""

import hashlib
import json
import os
from pathlib import Path
import pty
import select
import queue
import signal
import socket
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
CLI = Path(sys.argv.pop(1)).resolve() if len(sys.argv) > 1 else ROOT / ".build/debug/arrivectl"
HOOK = ROOT / "Integrations/zsh/arrive.zsh"


class Receiver(socketserver.StreamRequestHandler):
    """Scripted protocol peer. Capture actual messages, never the token."""

    def handle(self):
        line = self.rfile.readline()
        if not line:  # An unpaired or revoked client closes before sending hello.
            return
        hello = json.loads(line)
        source = hello["source"]
        token = Path(self.server.server_address).parent / f"{source}.token"
        if not token.exists() or hello["token"] != token.read_text():
            return
        self.reply(v=1, type="ready", source=source)
        for line in self.rfile:
            data = json.loads(line)
            self.server.frames.put(data)
            self.reply(v=1, type="ack", id=data["id"], seq=data["seq"], result="applied")
            if self.server.disconnect:
                return

    def reply(self, **data):
        self.wfile.write(json.dumps(data).encode() + b"\n")


class CLITests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(dir="/private/tmp", prefix="arrive-cli.")
        self.addCleanup(directory.cleanup)
        self.home = Path(directory.name)
        self.env = dict(os.environ, ARRIVE_HOME=directory.name, ARRIVE_CLI=str(CLI), ARRIVE_ZSH_IGNORE="")
        self.frames = queue.Queue()

    def cli(self, *args, data=b"", timeout=5):
        return subprocess.run(
            [CLI, *args], input=data, capture_output=True, env=self.env, timeout=timeout
        )

    def start_hub(self, disconnect=False):
        self.assertEqual(self.cli("pair", "cli").returncode, 0)
        path = self.cli("socket-path").stdout.decode().strip()
        self.assertEqual(Path(path), self.home / "hub.sock")
        hub = socketserver.ThreadingUnixStreamServer(path, Receiver)
        os.chmod(path, 0o600)
        hub.frames = self.frames
        hub.disconnect = disconnect
        hub.daemon_threads = True
        threading.Thread(target=hub.serve_forever, args=(0.05,), daemon=True).start()
        self.addCleanup(hub.server_close)
        self.addCleanup(hub.shutdown)
        return hub

    def test_closed_agent_hook_drains_large_tool_results(self):
        # communicate(input=...) swallows BrokenPipeError. Write the pipe
        # ourselves so a successful exit cannot hide a truncated transfer.
        for provider in ("claude", "codex"):
            for size in (200 * 1024, 2 * 1024 * 1024):
                with self.subTest(provider=provider, size=size):
                    data = json.dumps(dict(session_id="sample", hook_event_name="PostToolUse",
                                           tool_response="x" * size)).encode()
                    with subprocess.Popen([CLI, "agent-hook", provider], stdin=subprocess.PIPE,
                                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=self.env) as proc:
                        self.assertEqual(proc.stdin.write(data), len(data))
                        proc.stdin.close()
                        self.assertEqual(proc.wait(timeout=1), 0)
                        self.assertEqual(proc.stdout.read() + proc.stderr.read(), b"")
        self.assertFalse(list(self.home.iterdir()))

    def test_agent_ask_is_silent_without_a_click(self):
        ask = (b'{"hook_event_name":"PermissionRequest","session_id":"sample","tool_name":"Bash",'
               b'"tool_input":{"command":"true"}}')
        quiet = (0, b"", b"")
        # Arrive is closed, the agent is unknown or can't be answered.
        for args in [(), ("claude",), ("codex",), ("unknown",), ("claude", "extra")]:
            result = self.cli("agent-ask", *args, data=ask, timeout=2)
            self.assertEqual((result.returncode, result.stdout, result.stderr), quiet)
        self.assertFalse(list(self.home.iterdir()))

        path = self.home / "agt.sock"
        key = self.home / "agent-v1.key"
        key.write_text(os.urandom(32).hex())
        key.chmod(0o600)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            server.bind(str(path))
            path.chmod(0o600)
            server.listen(4)
            server.settimeout(2)

            def exchange(reply, env=self.env):
                with subprocess.Popen([CLI, "agent-ask", "claude"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, env=env) as proc:
                    proc.stdin.write(ask)
                    proc.stdin.close()
                    with server.accept()[0] as peer:
                        peer.settimeout(2)
                        with peer.makefile("rb") as incoming:
                            frame = json.loads(incoming.readline(65538))
                            self.assertNotIn("packet", frame)
                            if reply == "kill":
                                proc.terminate()
                                self.assertEqual(incoming.read(1), b"", "a stopped hook must hang up")
                            elif reply is not None:
                                peer.sendall(json.dumps(reply(frame["ask"]["id"])).encode() + b"\n")
                    code = proc.wait(timeout=3)
                    return code, proc.stdout.read(), proc.stderr.read()

            for allow, behavior in ((True, "allow"), (False, "deny")):
                code, out, err = exchange(lambda id: dict(v=1, id=id, allow=allow))
                self.assertEqual((code, err), (0, b""))
                self.assertEqual(json.loads(out)["hookSpecificOutput"]["decision"]["behavior"], behavior)
            for reply in (None, lambda id: {}, lambda id: dict(v=1, id=id), lambda id: dict(v=1, id=id, allow="true"),
                          lambda id: dict(v=1, id="00000000-0000-0000-0000-000000000000", allow=True)):
                self.assertEqual(exchange(reply), quiet)
            code, out, _ = exchange("kill")
            self.assertEqual((code, out), (-signal.SIGTERM, b""))

            # Scripts have nobody to answer, so they must not wait at all.
            before = time.monotonic()
            result = subprocess.run([CLI, "agent-ask", "claude"], input=ask, capture_output=True, timeout=2,
                                    env=dict(self.env, CLAUDE_CODE_ENTRYPOINT="sdk-cli"))
            self.assertLess(time.monotonic() - before, 1)
            self.assertEqual((result.returncode, result.stdout, result.stderr), quiet)
            for invalid in (b"bad", b"{}", ask.replace(b"PermissionRequest", b"PreToolUse"), b" " * (1024 * 1024 + 1)):
                result = self.cli("agent-ask", "claude", data=invalid, timeout=2)
                self.assertEqual((result.returncode, result.stdout, result.stderr), quiet)

    def test_every_new_agent_reaches_arrive_in_its_own_words(self):
        base = {"session_id": "s1", "cwd": "/Users/me/acme", "prompt": "Fix the test"}
        samples = {name: dict(base, hook_event_name="UserPromptSubmit")
                   for name in ("qwen", "qoder", "droid", "copilot", "kiro", "kimi")}
        samples["gemini"] = dict(base, hook_event_name="BeforeAgent")
        samples["antigravity"] = {"hookEventName": "PreInvocation", "conversationId": "s1", "invocationNum": 0,
                                  "cwd": "/Users/me/acme", "lastUserInput": "Fix the test"}
        path, key = self.home / "agt.sock", self.home / "agent-v1.key"
        key.write_text(os.urandom(32).hex())
        key.chmod(0o600)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            server.bind(str(path))
            path.chmod(0o600)
            server.listen(2)
            server.settimeout(1)
            for provider, sample in samples.items():
                with self.subTest(provider):
                    result = self.cli("agent-hook", provider, data=json.dumps(sample).encode(), timeout=1)
                    self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b"", b""))
                    with server.accept()[0] as peer, peer.makefile("rb") as incoming:
                        packet = json.loads(incoming.readline(4098))["packet"]
                    self.assertEqual([packet[k] for k in ("provider", "event", "session", "title", "project")],
                                     [provider, "UserPromptSubmit", "s1", "Fix the test", "acme"])

    def test_agent_hook_is_one_way_even_with_an_unresponsive_receiver(self):
        data = b'{"hook_event_name":"PreToolUse","session_id":"sample","tool_name":"Bash"}'
        for args in [(), ("unknown",), ("codex",), ("claude",)]:
            result = self.cli("agent-hook", *args, data=data, timeout=1)
            self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b"", b""))
        self.assertFalse(list(self.home.iterdir()))

        path = self.home / "agt.sock"
        key = self.home / "agent-v1.key"
        key.write_text(os.urandom(32).hex())
        key.chmod(0o600)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            server.bind(str(path))
            path.chmod(0o600)
            server.listen(2)
            server.settimeout(1)
            for provider in ("claude", "codex"):
                # Accept only after the child exits. No response can be necessary.
                before = time.monotonic()
                result = self.cli("agent-hook", provider, data=data, timeout=1)
                self.assertLess(time.monotonic() - before, 0.2)
                self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b"", b""))
                with server.accept()[0] as peer:
                    peer.settimeout(1)
                    with peer.makefile("rb") as incoming:
                        frame = json.loads(incoming.readline(4098))
                        self.assertEqual(frame["packet"]["provider"], provider)
                        self.assertFalse(incoming.read(1))
            for invalid in (b"bad", b"{}", b" " * (1024 * 1024 + 1)):
                result = self.cli("agent-hook", "codex", data=invalid, timeout=1)
                self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b"", b""))
            # Leave stdin open. The CLI's own watchdog must release the caller.
            with subprocess.Popen([CLI, "agent-hook", "claude"], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=self.env) as proc:
                self.assertEqual(proc.wait(timeout=1), 0)
                self.assertEqual(proc.stdout.read() + proc.stderr.read(), b"")

    def test_no_hub(self):
        data = b"stdin\x00\xfe\n"
        literal = "$(printf secret); alpha beta"
        command = 'cat; printf "%s" "$1"; printf error >&2; exit 43'
        result = self.cli("run", "/bin/sh", "-c", command, "sh", literal, data=data)
        self.assertEqual(result.stdout, data + literal.encode())
        self.assertEqual(result.stderr, b"error")
        self.assertEqual(result.returncode, 43)
        self.assertFalse(list(self.home.glob("stderr-*")))
        self.assertEqual(self.cli("run", "arrive-nonexistent-command").returncode, 127)
        self.assertEqual(self.cli("run", "--", "true").returncode, 0)

    def test_real_commands_and_error_tail(self):
        self.start_hub()
        for code, state in [(0, "succeeded"), (7, "failed")]:
            script = 'i=0; while [ $i -lt 31 ]; do echo "private $i" >&2; i=$((i+1)); done'
            result = self.cli("run", "--capture-errors", "/bin/sh", "-c", script + f"; exit {code}")
            self.assertEqual(result.returncode, code)
            self.assertEqual(result.stderr.decode().splitlines(), [f"private {n}" for n in range(31)])
            first, last = self.frames.get(timeout=1), self.frames.get(timeout=1)
            self.assertEqual((first["source"], last["source"]), ("cli", "cli"))
            self.assertEqual((first["title"], first["state"], first["seq"]), ("sh", "running", 1))
            self.assertEqual((last["id"], last["startedAt"]), (first["id"], first["startedAt"]))
            self.assertEqual((last["seq"], last["state"]), (2, state))
            self.assertNotIn("private", json.dumps([first, last]))
            self.assertNotIn("/bin", json.dumps([first, last]))
            tail = self.home / f"stderr-{first['id']}.txt"
            self.assertEqual(tail.exists(), code != 0)
            if code:
                self.assertEqual(stat.S_IMODE(tail.stat().st_mode), 0o600)
                self.assertEqual(tail.read_text().splitlines(), [f"private {n}" for n in range(11, 31)])

    def test_learning_stays_out_of_activity_frames(self):
        self.start_hub()
        project = self.home / "personal project"
        project.mkdir()
        signature = hashlib.sha256(b"sh").hexdigest().encode()
        digest = hashlib.sha256(signature + b"\0" + os.fsencode(project)).hexdigest()
        keys = {"v", "type", "source", "id", "seq", "title", "state", "progress",
                "eta", "startedAt", "updatedAt", "action"}
        for disabled in ("0", "1"):
            env = dict(self.env, ARRIVE_DISABLE_LEARNING=disabled)
            with subprocess.Popen([CLI, "run", "/bin/sh", "-c", "read answer", "private-argument"],
                                  stdin=subprocess.PIPE, env=env, cwd=project) as job:
                try:
                    start = self.frames.get(timeout=3)
                    context = self.home / f"runcontext-cli-{start['id']}"
                    if disabled == "0":
                        self.assertEqual(context.read_text(), digest)
                        self.assertEqual(stat.S_IMODE(context.stat().st_mode), 0o600)
                    else:
                        self.assertFalse(context.exists())
                finally:
                    job.communicate(input=b"done\n", timeout=3)
                self.assertEqual(job.returncode, 0)
                self.assertFalse(context.exists())
            end = self.frames.get(timeout=1)
            self.assertEqual((start["state"], end["state"]), ("running", "succeeded"))
            for frame in (start, end):
                self.assertEqual(set(frame), keys)
                self.assertEqual(frame["title"], "sh")
                self.assertIsNone(frame["eta"])
                self.assertIsNone(frame["progress"])
                serialized = json.dumps(frame)
                for private in (digest, str(project), "private-argument"):
                    self.assertNotIn(private, serialized)

    def test_wrapper_learning_uses_task_without_changing_title(self):
        self.start_hub()
        command = self.home / "npm"
        command.write_text("#!/bin/sh\nread result\n")
        command.chmod(0o700)
        env = dict(self.env, ARRIVE_DISABLE_LEARNING="0")
        for args, task in [
            (["test", "--token", "private"], b"npm\0test"),
            (["run", "build", "private"], b"npm\0run\0build"),
            (["install", "private"], b"npm\0install"),
        ]:
            signature = hashlib.sha256(task).hexdigest().encode()
            expected = hashlib.sha256(signature + b"\0" + os.fsencode(self.home)).hexdigest()
            with subprocess.Popen([CLI, "run", command, *args], env=env, cwd=self.home,
                                  stdin=subprocess.PIPE) as wrapped:
                try:
                    start = self.frames.get(timeout=3)
                    self.assertEqual(start["title"], "npm")
                    self.assertNotIn("private", json.dumps(start))
                    context = self.home / f"runcontext-cli-{start['id']}"
                    self.assertEqual(context.read_text(), expected)
                finally:
                    wrapped.communicate(input=b"done\n", timeout=3)
                self.assertEqual(wrapped.returncode, 0)
                self.assertEqual(self.frames.get(timeout=1)["state"], "succeeded")

    def test_capture_utf8_boundary_and_binary_stderr(self):
        # A 16 KiB cut through an emoji must not discard complete lines after it.
        suffix = "\néchec à Bogotá 🚧\n".encode()
        aligned = b"a" * (16384 - len(suffix)) + suffix
        cases = [
            (b"discarded\n" + aligned, aligned.rstrip(b"\n")),
            (b"x" + "😅".encode() + b"a" * (16384 - len(suffix) - 2) + suffix, suffix.strip()),
            ("😅".encode() + b"y" * 16382, b"y" * 16382),
            (b"a\nbroken\xfftext\n", None),
        ]
        for data, expected in cases:
            with self.subTest(length=len(data)):
                result = self.cli("run", "--capture-errors", "/bin/sh", "-c", "cat >&2; exit 1", data=data)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stderr, data)
                previews = list(self.home.glob("stderr-*.txt"))
                self.assertEqual(len(previews), int(expected is not None))
                if previews:
                    self.assertEqual(previews[0].read_bytes(), expected)
                    previews[0].unlink()

    def test_wrapper_and_hook_exit_code_mapping(self):
        self.start_hub()
        codes = [0, 1, 129, 130, 131, 137, 143]
        # Exercise the actual precmd callback with each status, without waiting
        # ten seconds for every synthetic command to pass the hook threshold.
        shell = """
source "$1"
shift
for code in "$@"; do
  exec {_arrive_fd}>&1
  ( exit "$code" )
  _arrive_prompt
done
"""
        result = subprocess.run(["/bin/zsh", "-dfi", "-c", shell, "zsh", HOOK, *map(str, codes)],
                                text=True, capture_output=True, env=self.env, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "SFCCCFC")
        for code, outcome in zip(codes, result.stdout):
            with self.subTest(code=code):
                wrapped = self.cli("run", "/bin/sh", "-c", f"exit {code}")
                self.assertEqual(wrapped.returncode, code)
                self.assertEqual(self.frames.get(timeout=2)["state"], "running")
                expected = {"C": "cancelled", "F": "failed", "S": "succeeded"}[outcome]
                self.assertEqual(self.frames.get(timeout=2)["state"], expected)

    def test_zsh_subcommand_digest_is_private(self):
        # Observe the actual helper argv. Only the basename and opaque task
        # signature may follow the observer's PID, even for module invocations.
        stub = self.home / "observer"
        stub.write_text('#!/bin/sh\nread -r result\nprintf "%s|%s|%s\\n" "$#" "$3" "$4" >> "$ARRIVE_HOME/results"\n')
        stub.chmod(0o700)
        cases = [
            ("npm test --token secret", b"npm\0test"),
            ("npm install package", b"npm\0install"),
            ("npm run build private", b"npm\0run\0build"),
            ("git clone https://example.org/private", b"git\0clone"),
            ("make -j8", None),
            ("make clean", b"make\0clean"),
            ("python -m pytest file.py", b"pytest"),
            ("npx --yes vite build", b"vite\0build"),
        ]
        for name in {line.split()[0] for line, _ in cases}:
            (self.home / name).symlink_to("/usr/bin/true")
        shell = """
source "$1"
shift
for line in "$@"; do
  _arrive_before "$line"
  _arrive_prompt
done
"""
        env = dict(self.env, ARRIVE_CLI=str(stub), PATH=f"{self.home}:/usr/bin:/bin")
        env.pop("ARRIVE_DISABLE_LEARNING", None)
        result = subprocess.run(["/bin/zsh", "-dfi", "-c", shell, "zsh", HOOK, *(case[0] for case in cases)],
                                text=True, capture_output=True, env=env, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        output = self.home / "results"
        for _ in range(100):
            if output.exists() and len(output.read_text().splitlines()) == len(cases):
                break
            threading.Event().wait(0.02)
        expected = [f"{4 if key else 3}|{line.split()[0]}|{hashlib.sha256(key).hexdigest() if key else ''}"
                    for line, key in cases]
        self.assertCountEqual(output.read_text().splitlines(), expected)

    def test_zsh_skips_interactive_and_custom_names(self):
        skipped = [
            "vim README", "nvim", "less notes", "man ls", "ssh host", "top", "htop", "tmux",
            "python", "python3.13", "python -q", "python -i code.py", "node", "node --interactive",
            "claude", "codex", "localtool job", "other", "arrivectl run task",
            "git commit", "git commit --amend", "git rebase -i HEAD", "git merge branch",
            "git tag -a v1", "git -C repo commit", "psql", "psql mydb", "mysql -u user",
            "sqlite3", "sqlite3 data.db", "sqlite3 -readonly data.db", "redis-cli",
            "redis-cli -h localhost -p 6379", "mongosh", "mongosh localhost:27017",
            "ruby", "php -a", "lua", "lua -i my.lua", "docker run -it alpine",
            "docker exec -ti db sh", "docker run --rm --interactive --tty alpine",
            "npm run dev", "vite", "vite --host", "rails s", "rails server",
        ]
        tracked = [
            "python3.13 -u code.py", "python -m pytest", "node task.js", "localtool2", "task",
            "git commit -m test", "git commit -am test", "git commit --message=test",
            "git commit --amend --no-edit", "git merge -m test branch", "git tag -F notes v1",
            "git pull", "psql -f migration.sql", "psql --command=vacuum", "mysql -e STATUS",
            "sqlite3 data.db VACUUM", "redis-cli PING", "redis-cli -h localhost INFO",
            "mongosh scripts/setup.js", "mongosh --eval hello", "ruby task.rb", "php task.php",
            "lua task.lua", "docker run --init image", "docker exec db task", "docker build .",
            "npm run build", "npm run dev:build", "vite build", "rails test",
        ]
        # Resolve fake command names using PATH. No editors or remote sessions launch.
        for name in {line.split()[0] for line in skipped + tracked}:
            (self.home / name).symlink_to("/usr/bin/true")
        skipped += [str(self.home / "localtool") + " job", str(self.home / "vim")]
        shell = """
source "$1"
shift
IFS=:
for line in "$@"; do
  _arrive_before "$line"
  print -r -- "${+_arrive_fd}"
  _arrive_prompt
done
"""
        env = dict(self.env, ARRIVE_CLI="/usr/bin/true", ARRIVE_ZSH_IGNORE="other localtool *",
                   PATH=f"{self.home}:/usr/bin:/bin")
        result = subprocess.run(["/bin/zsh", "-dfi", "-c", shell, "zsh", HOOK, *skipped, *tracked],
                                text=True, capture_output=True, env=env, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        observed = result.stdout.splitlines()
        self.assertEqual(len(observed), len(skipped) + len(tracked))
        for command, tracked_flag in zip(skipped + tracked, observed):
            with self.subTest(command=command):
                self.assertEqual(tracked_flag, "0" if command in skipped else "1")

    def test_interrupt_forwarding(self):
        self.start_hub()
        with subprocess.Popen([CLI, "run", "sleep", "15"], env=self.env, start_new_session=True) as wrapped:
            self.assertEqual(self.frames.get(timeout=2)["state"], "running")
            wrapped.send_signal(signal.SIGINT)
            self.assertEqual(wrapped.wait(timeout=3), 130)
            self.assertEqual(self.frames.get(timeout=1)["state"], "cancelled")

    def test_foreground_interrupt_once(self):
        # Observe actual signal deliveries independent of Python's coalescing
        # of pending callbacks. Ctrl-C is broadcast by the controlling TTY.
        code = """
import os, signal, time
r,w = os.pipe()
os.set_blocking(r, False)
os.set_blocking(w, False)
signal.signal(signal.SIGINT, lambda *_: None)
signal.set_wakeup_fd(w)
print("armed", flush=True)
time.sleep(.4)
print("count=" + str(len(os.read(r, 256))), flush=True)
"""
        for _ in range(3):
            pid, tty = pty.fork()
            if pid == 0:
                os.execve(CLI, [str(CLI), "run", sys.executable, "-c", code], self.env)
            try:
                self.assertTrue(select.select([tty], [], [], 3)[0])
                self.assertIn(b"armed", os.read(tty, 256))
                os.write(tty, b"\x03")
                output = b""
                while b"count=" not in output and select.select([tty], [], [], 2)[0]:
                    chunk = os.read(tty, 256)
                    if not chunk:
                        break
                    output += chunk
                self.assertIn(b"count=1", output)
            finally:
                os.close(tty)
                os.waitpid(pid, 0)

    def test_internal_sources_cannot_pair(self):
        for source in ("arrive.timer", "arrive.alarm", "arrive.future"):
            self.assertNotEqual(self.cli("pair", source).returncode, 0)

    def test_publish(self):
        self.start_hub()
        self.cli("run", "true")
        event = self.frames.get(timeout=1)
        self.frames.get(timeout=1)
        event["source"] = "other"
        line = json.dumps(event).encode() + b"\n"
        self.assertNotEqual(self.cli("publish", "other", data=line).returncode, 0)
        self.assertEqual(self.cli("pair", "other").returncode, 0)
        result = self.cli("publish", "other", data=line)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout)["result"], "applied")
        self.assertEqual(self.frames.get(timeout=1), event)
        for bad in [line[:-1], b"\xff\n", b"x" * 16385, b'{"v":1,' + line[1:]]:
            self.assertEqual(self.cli("publish", "other", data=bad).returncode, 65)
        self.assertEqual(self.cli("revoke", "other").returncode, 0)
        self.assertNotEqual(self.cli("publish", "other", data=line).returncode, 0)

    def test_restart_and_silent_heartbeat(self):
        hub = self.start_hub(disconnect=True)
        with subprocess.Popen([CLI, "run", "sleep", "9.5"], env=self.env) as wrapped:
            first = self.frames.get(timeout=2)
            hub.shutdown()
            hub.server_close()
            Path(hub.server_address).unlink()
            self.start_hub()
            heartbeat = self.frames.get(timeout=10)
            self.assertEqual(heartbeat["state"], "running")
            self.assertEqual(heartbeat["seq"], 2)
            self.assertEqual(heartbeat["id"], first["id"])
            self.assertEqual(wrapped.wait(timeout=3), 0)
            self.assertEqual(self.frames.get(timeout=1)["state"], "succeeded")

    def test_zsh_survives_dead_observer_and_preserves_signal_traps(self):
        # The mock exits before precmd can report the job, leaving a broken pipe.
        for custom in (False, True):
            install = "trap 'print USER_PIPE' PIPE" if custom else ""
            check = "kill -s PIPE $$" if custom else ""
            shell = f"""
{install}
source "{HOOK}"
sleep 0.15
print -r -- "survived result=$?"
{check}
arrive-disable
exit 0
"""
            result = subprocess.run(["/bin/zsh", "-dfi"], input=shell, text=True,
                                    capture_output=True, timeout=5,
                                    env=dict(self.env, ARRIVE_CLI="/usr/bin/true"))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines(),
                             ["survived result=0"] + (["USER_PIPE"] if custom else []))

    def test_zsh_relative_helper_and_match_state(self):
        # A relative override must continue to refer to the chosen executable
        # after cd. Hook command filtering must not overwrite user captures.
        stub = self.home / "stub"
        stub.write_text('#!/bin/sh\nread -r result\nprintf "%s %s\\n" "$3" "$result" >> "$ARRIVE_HOME/results"\n')
        stub.chmod(0o700)
        shell = f"""
source "{HOOK}"
cd /
[[ abc =~ '(b)' ]]
/usr/bin/false
print -r -- "result=$? match=$MATCH group=$match[1]"
arrive-disable
exit 0
"""
        result = subprocess.run(["/bin/zsh", "-dfi"], input=shell, text=True, cwd=self.home,
                                capture_output=True, timeout=5, env=dict(self.env, ARRIVE_CLI="./stub"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "result=1 match=b group=b")
        output = self.home / "results"
        # The observer runs asynchronously and can finish after zsh exits.
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if output.exists() and output.stat().st_size:
                break
            time.sleep(0.02)
        self.assertEqual(output.read_text().splitlines(), ["false F"])

    def test_zsh_foreground_only(self):
        self.start_hub()
        self.assertEqual(self.cli("pair", "cli.zsh").returncode, 0)
        shell = f"""
source "{HOOK}"
sleep 0.05
sleep 0.05 | cat
sleep 11
arrive-disable
exit
"""
        result = subprocess.run(["/bin/zsh", "-dfi"], input=shell, text=True,
                                capture_output=True, env=self.env, timeout=17)
        self.assertEqual(result.returncode, 0, result.stderr)
        first, last = self.frames.get(timeout=2), self.frames.get(timeout=2)
        self.assertEqual((first["source"], last["source"]), ("cli.zsh", "cli.zsh"))
        self.assertEqual((first["title"], first["state"]), ("sleep", "running"))
        self.assertEqual(last["state"], "succeeded")
        self.assertEqual(last["id"], first["id"])
        self.assertTrue(self.frames.empty())


if __name__ == "__main__":
    unittest.main(verbosity=2)
