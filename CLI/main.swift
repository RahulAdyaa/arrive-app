import ArriveIPC
import Darwin
import Foundation
import HubCore

let usage = """
Usage: arrivectl run [--capture-errors] [--] <command> [arguments...]
       arrivectl socket-path
       arrivectl pair <source>
       arrivectl revoke <source>
       arrivectl media-pair
       arrivectl media-revoke
       arrivectl publish [source]
       arrivectl agent-hook \(AgentProvider.allCases.map(\.rawValue).joined(separator: "|"))
       arrivectl agent-ask claude

Run a command and report its outcome and executable name to Arrive.
For time estimates Arrive saves successful durations under a local hash
of the tool name, up to two recognized task words and working directory.
Activity messages never include command arguments or project paths.
Set ARRIVE_DISABLE_LEARNING=1 to skip learning and estimates for a run.
Reporting is best effort, even when the app is unavailable.
--capture-errors tees stderr and saves up to 20 lines locally on failure.
This can include sensitive text and changes whether stderr looks like a TTY.
Avoid --capture-errors for commands that leave background processes running.
Writing to inherited stderr after the wrapper exits can cause SIGPIPE.

Media-pair and media-revoke manage browser music access separately.
Pair creates or rotates a private source credential. Publish reads one v1
JSON activity per line from stdin and writes acknowledgments to stdout.
The app pairs cli (run and default publish) and cli.zsh (automatic tracking)
separately. Automatic jobs skip individual success banners.
"""

func fail(_ message: String, code: Int32 = 1) -> Never {
    fputs("arrivectl: \(message)\n", stderr)
    exit(code)
}

func checkedSource(_ name: String) -> String {
    guard Wire.validSource(name) else { fail("invalid source name", code: 64) }
    return name
}

// Keep the original bytes until validation. readLine() would replace invalid
// UTF-8, accept a missing LF and allocate an unbounded buffer for a bad line.
func publish(source: String) throws {
    let client = HubClient(paths: try HubPaths(), source: source)
    defer { client.close() }
    var bytes = [UInt8](repeating: 0, count: 4096)
    var line = Data()
    while true {
        let count = read(STDIN_FILENO, &bytes, bytes.count)
        if count < 0 && errno == EINTR { continue }
        if count < 0 { fail("cannot read standard input") }
        if count == 0 {
            guard line.isEmpty else { fail("expected a final newline", code: 65) }
            return
        }
        for byte in bytes.prefix(count) {
            if byte != 0x0A {
                guard line.count < 16_384 else { fail("activity exceeds 16384 bytes", code: 65) }
                line.append(byte)
                continue
            }
            guard let frame = try? Wire.decodeActivity(line, source: source) else {
                fail("invalid v1 activity for this source", code: 65)
            }
            let applied = try client.send(frame)
            let ack: [String: Any] = ["v": 1, "type": "ack", "id": frame.id,
                                      "seq": frame.seq, "result": applied ? "applied" : "ignored"]
            var data = try JSONSerialization.data(withJSONObject: ack)
            data.append(0x0A)
            try FileHandle.standardOutput.write(contentsOf: data)
            line.removeAll(keepingCapacity: true)
        }
    }
}

let args = CommandLine.arguments
if args.dropFirst().first == "claude-usage" {
    if args.count == 2 || (args.count == 3 && args[2] == "--forward") {
        ClaudeStatusLine.run(forward: args.count == 3)
    }
    _exit(0)
}
if args.dropFirst().first == "agent-hook" {
    // No diagnostics, context, status or decisions may escape into a hook.
    // Reserve launch time within the 200 ms budget even if stdin never closes.
    let provider = args.count == 3 ? AgentProvider(rawValue: args[2]) : nil
    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(AgentHook.limit(provider))) {
        _exit(0)
    }
    let sink = open("/dev/null", O_WRONLY)
    if sink >= 0 {
        _ = dup2(sink, STDOUT_FILENO)
        _ = dup2(sink, STDERR_FILENO)
        if sink > STDERR_FILENO { close(sink) }
    }
    if let provider { AgentHook.submit(provider) }
    _exit(0)
}
if args.dropFirst().first == "agent-ask" {
    // Prints one decision after a click in Arrive. Every other ending prints
    // nothing and exits 0, which leaves the agent's own prompt in charge.
    DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(AgentHook.answerLimit + 5)) { _exit(0) }
    signal(SIGPIPE, SIG_IGN)
    if args.count == 3, let provider = AgentProvider(rawValue: args[2]), let answer = AgentHook.ask(provider) {
        _ = answer.withUnsafeBytes { write(STDOUT_FILENO, $0.baseAddress, $0.count) }
    }
    _exit(0)
}
if args.count == 2, args[1] == "--help", !OldUpdate.makeRoom() { exit(1) }
do {
    switch args.dropFirst().first {
    case "run":
        var index = 2
        let capture = args.count > index && args[index] == "--capture-errors"
        if capture { index += 1 }
        if args.count > index && args[index] == "--" { index += 1 }
        guard args.count > index, !args[index].isEmpty else {
            fail("expected a command to run", code: 64)
        }
        exit(runCommand(at: index, capture: capture))
    case "socket-path" where args.count == 2:
        print(try HubPaths().socketPath)
    case "media-pair" where args.count == 2:
        try HubPaths().pairMedia()
        print("Paired browser music.")
    case "media-revoke" where args.count == 2:
        try HubPaths().revokeMedia()
        print("Revoked browser music.")
    case "pair" where args.count == 3:
        let source = checkedSource(args[2])
        try HubPaths().pair(source)
        print("Paired \(source).")
    case "revoke" where args.count == 3:
        let source = checkedSource(args[2])
        try HubPaths().revoke(source)
        print("Revoked \(source).")
    case "publish" where args.count <= 3:
        try publish(source: checkedSource(args.count == 3 ? args[2] : "cli"))
    case "_observe-zsh" where args.count == 4 || args.count == 5:
        guard let parent = pid_t(args[2]), parent > 1, getppid() == parent else { exit(1) }
        observeShell(parent: parent, title: args[3], signature: args.count == 5 ? args[4] : nil)
    case nil, "-h", "--help", "help":
        print(usage)
    default:
        fail(usage, code: 64)
    }
} catch {
    // Never echo a token or a raw activity on failure.
    fail("could not complete \(args[1]). Check the app, source pairing and directory permissions.")
}
