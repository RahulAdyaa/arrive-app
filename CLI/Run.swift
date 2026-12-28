import ArriveIPC
import Darwin
import Foundation
import HubCore

// The child inherits our foreground process group and terminal. A direct
// signal to just the wrapper (e.g. from an IDE) also needs to reach it.
private var childPID: sig_atomic_t = 0
private let interruptions = [SIGINT, SIGTERM, SIGHUP, SIGQUIT]

func runCommand(at index: Int, capture: Bool) -> Int32 {
    let executable = CommandLine.arguments[index]
    let signature = ProcessInfo.processInfo.environment["ARRIVE_DISABLE_LEARNING"] == "1" ? nil :
        RunContext.signature(command: executable, arguments: Array(CommandLine.arguments.dropFirst(index + 1).prefix(16)))
    let reporter = Reporter(executable: executable, signature: signature)
    let errors = capture ? ErrorCapture() : nil
    var actions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else {
        fail("could not prepare the child process", code: 126)
    }
    defer { posix_spawn_file_actions_destroy(&actions) }
    errors?.redirect(&actions)

    // Hold signals until we can forward them to a valid PID. Restore the
    // original mask in the child, before it executes the requested program.
    var attrs: posix_spawnattr_t?
    guard posix_spawnattr_init(&attrs) == 0 else {
        fail("could not prepare the child process", code: 126)
    }
    defer { posix_spawnattr_destroy(&attrs) }
    var blocked = sigset_t()
    var previous = sigset_t()
    for number in interruptions {
        sigaddset(&blocked, number)
    }
    pthread_sigmask(SIG_BLOCK, &blocked, &previous)
    // The tty driver delivers Ctrl-C and Ctrl-\ to *every* member of
    // the foreground group. The child receives them directly. In a detached
    // invocation the wrapper is responsible for forwarding these as well.
    let terminal = open("/dev/tty", O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    let foreground = terminal >= 0 && tcgetpgrp(terminal) == getpgrp()
    if terminal >= 0 { close(terminal) }
    for number in interruptions {
        if foreground && (number == SIGINT || number == SIGQUIT) {
            // A caught signal resets to default on exec. SIG_IGN would be inherited.
            signal(number) { _ in }
            continue
        }
        signal(number) { received in
            let pid = childPID
            if pid > 0 { kill(pid, received) }
        }
    }
    posix_spawnattr_setsigmask(&attrs, &previous)
    posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETSIGMASK))

    var pid: pid_t = 0
    // Forward the OS argv directly. No shell interpolation or String roundtrip.
    let argv = CommandLine.unsafeArgv.advanced(by: index)
    let error = posix_spawnp(&pid, argv.pointee!, &actions, &attrs, argv, environ)
    if error == 0 { childPID = pid }
    pthread_sigmask(SIG_SETMASK, &previous, nil)
    guard error == 0 else {
        fputs("arrivectl: \(reporter.title): \(String(cString: strerror(error)))\n", stderr)
        reporter.finish(.failed)
        return error == ENOENT ? 127 : 126
    }

    errors?.start()
    let child = pid
    reporter.start { kill(child, 0) == 0 }
    var status: Int32 = 0
    var result: pid_t
    repeat {
        result = waitpid(child, &status, 0)
    } while result == -1 && errno == EINTR
    childPID = 0
    guard result == child else {
        // We can't establish what happened. Leave the activity to go lost.
        fputs("arrivectl: could not observe child exit\n", stderr)
        return 125
    }

    // Darwin's WTERMSIG/WEXITSTATUS macros aren't imported into Swift.
    let terminationSignal = status & 0x7f
    let code = terminationSignal == 0 ? ((status >> 8) & 0xff) : 128 + terminationSignal
    let state: ActivityState
    if code == 0 {
        state = .succeeded
    } else if interruptions.contains(code - 128) {
        // Match the zsh hook even when a program handles the signal and exits
        // with its conventional status (HUP 129, INT 130, QUIT 131, TERM 143).
        state = .cancelled
    } else {
        state = .failed
    }
    errors?.finish(saveFor: state == .failed ? reporter.id : nil)
    reporter.finish(state)
    return code
}
