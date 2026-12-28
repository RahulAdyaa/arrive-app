import ArriveIPC
import Darwin
import Foundation
import HubCore

/// One serial sender per run. The wrapped process never waits on socket I/O.
final class Reporter {
    let id = UUID().uuidString.lowercased()
    let title: String
    private let source: TerminalSource
    private let command: String
    private let signature: String?
    private var context: RunContext?
    private let startedAt: Date
    private let queue = DispatchQueue(label: "arrive.cli.reporter")
    private var timer: DispatchSourceTimer?
    private var client: HubClient?
    private var sequence = 0
    private var finished = false

    init(executable: String, source: TerminalSource = .run, signature: String? = nil,
         startedAt: Date = Date()) {
        self.source = source
        self.signature = signature
        self.startedAt = startedAt
        self.command = (executable as NSString).lastPathComponent
        let safe = command.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }.prefix(128)
        let label = String(String.UnicodeScalarView(safe)).trimmingCharacters(in: .whitespaces)
        self.title = label.isEmpty || label == "/" ? "Command" : label
    }

    func start(whileAlive: @escaping () -> Bool) {
        queue.async {
            self.snapshot(.running)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            // Leave some margin for scheduling and a failed connection.
            timer.schedule(deadline: .now() + 8, repeating: 8, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in
                guard let self, !self.finished, whileAlive() else { return }
                self.snapshot(.running)
            }
            self.timer = timer
            timer.activate()
        }
    }

    func finish(_ state: ActivityState) {
        let sent = DispatchSemaphore(value: 0)
        queue.async {
            self.finished = true
            self.timer?.cancel()
            self.snapshot(state)
            self.client?.close()
            self.context?.close()
            sent.signal()
        }
        // A missing hub fails immediately. Even a hung peer cannot hold the
        // wrapper open indefinitely after the child has already exited.
        _ = sent.wait(timeout: .now() + .milliseconds(250))
    }

    private func snapshot(_ state: ActivityState) {
        sequence += 1
        let frame = Activity(source: source.rawValue, id: id, seq: sequence, title: title,
                             state: state, startedAt: startedAt, updatedAt: Date())
        transmit(frame, attempt: 0)
    }

    private func transmit(_ frame: Activity, attempt: Int) {
        guard sequence == frame.seq else { return }
        do {
            if client == nil {
                let paths = try HubPaths()
                if context == nil, frame.state == .running,
                   ProcessInfo.processInfo.environment["ARRIVE_DISABLE_LEARNING"] != "1" {
                    context = RunContext(key: frame.key, command: command, signature: signature,
                                         directory: FileManager.default.currentDirectoryPath, paths: paths)
                }
                client = HubClient(paths: paths, source: source.rawValue)
            }
            _ = try client?.send(frame)
        } catch {
            client?.close()
            client = nil
            guard attempt < 2 else { return }
            if finished {
                // A cached socket may refer to a previous hub instance.
                if attempt == 0 { transmit(frame, attempt: 1) }
            } else {
                queue.asyncAfter(deadline: .now() + .milliseconds(attempt == 0 ? 350 : 1500)) {
                    self.transmit(frame, attempt: attempt + 1)
                }
            }
        }
    }
}
