import ArriveIPC
import Foundation
import Testing
@testable import Arrive

@MainActor
struct AgentTrackerTests {
    private final class Inputs {
        var time = Date(timeIntervalSinceReferenceDate: 1_000)
        var identity: UInt64? = 1
        var pids: Set<Int32> = [99]
        var owners: [AgentMonitor.Owner] = []
        var requests: [@MainActor ([String: ClaudeStatus]?) -> Void] = []
        var alerts: [([String], Bool)] = []
        var finishes: [AgentRow] = []
    }

    private let input: Inputs
    private let tracker: AgentTracker

    init() {
        let fake = Inputs()
        input = fake
        tracker = AgentTracker(automatic: false, now: { fake.time }, birth: { _ in fake.identity },
                               children: { _ in fake.pids }, list: { owners, reply in
                                   fake.owners = owners
                                   fake.requests.append(reply)
                               })
        tracker.onAttention = { rows, sound in fake.alerts.append((rows.map(\.session), sound)) }
        tracker.onFinished = { fake.finishes.append($0) }
    }

    private func advance(_ seconds: Double) {
        input.time.addTimeInterval(seconds)
        tracker.tick()
    }

    private func send(_ event: String, _ provider: AgentProvider = .codex, session: String = "main",
                      owner: Int32 = 44, tool: String? = nil, helper: String? = nil, request: String? = nil,
                      reason: String? = nil, task: String? = nil, turn: String? = nil, tty: String? = nil,
                      steps: AgentSteps? = nil, command: String? = nil, removed: Bool? = nil) {
        tracker.receive(.init(provider: provider, session: session, event: event, at: input.time, owner: owner,
                              tty: tty, project: "Example", title: event == "UserPromptSubmit" ? (helper ?? "Fix it") : nil,
                              tool: tool, helper: helper, request: request, reason: reason, task: task, turn: turn,
                              steps: steps, command: command, removed: removed))
    }

    private func listing(_ status: String, session: String = "main", reason: String = "input needed") throws {
        let reply = try #require(input.requests.first)
        input.requests.removeFirst()
        reply([session: .init(sessionId: session, status: status, waitingFor: reason)])
    }

    /// Codex's app asks for a suggested next message, in a chat of its own or
    /// in the one it is about.
    @Test func whatCodexAsksItselfIsNeverARow() {
        func own(_ session: String) {
            tracker.receive(.init(provider: .codex, session: session, event: "UserPromptSubmit", at: input.time,
                                  owner: 44, turn: "own", own: true))
        }
        own("other")
        send("PreToolUse", session: "other", tool: "Read", turn: "own")
        send("Stop", session: "other", turn: "own")
        send("Stop", session: "other")
        #expect(tracker.rows.isEmpty)

        send("UserPromptSubmit", turn: "a")
        advance(1)
        own("main")
        #expect(tracker.rows.first?.state == .working && tracker.rows.first?.title == "Fix it")
        send("Stop", turn: "own")
        #expect(tracker.rows.first?.state == .working)
        send("Stop", turn: "a")
        advance(1)
        own("main")
        send("PreToolUse", tool: "Read", turn: "own")
        send("Stop", turn: "own")
        #expect(tracker.rows.map(\.state) == [.finished] && input.alerts.isEmpty)
        send("UserPromptSubmit", turn: "b")
        #expect(tracker.rows.map(\.state) == [.working])
        // A chat that starts with one can still get a real task.
        send("UserPromptSubmit", session: "other", turn: "c")
        #expect(tracker.rows.count == 2)
    }

    @Test func codexQuestionClearsOnAnswerAndAutoDenialDoesNotAlert() {
        send("UserPromptSubmit", turn: "a")
        send("PermissionRequest", tool: "exec_command", request: "one")
        advance(0.036)
        send("PostToolUse", tool: "exec_command")
        advance(1)
        #expect(input.alerts.isEmpty)
        send("PreToolUse", tool: "request_user_input")
        advance(0.299)
        #expect(tracker.rows.first?.state == .working)
        advance(0.002)
        #expect(tracker.rows.first?.detail == "Has a question")
        advance(0.1)
        #expect(input.alerts.count == 1)
        send("PostToolUse", tool: "request_user_input")
        #expect(tracker.rows.first?.state == .working)
        send("Stop", turn: "old")
        tracker.receive(.init(provider: .codex, session: "main", event: "PermissionRequest",
                              at: input.time.addingTimeInterval(-1)))
        advance(1)
        #expect(tracker.rows.first?.state == .working)
        #expect(input.alerts.count == 1)
    }

    @Test func sessionCleanupPreservesTheOutcomeAndDuration() {
        send("UserPromptSubmit")
        advance(65)
        send("Stop")
        advance(0.03)
        send("SessionEnd")
        #expect(tracker.rows.first?.state == .finished)
        #expect(tracker.rows.first?.elapsed == 65)
        #expect(input.finishes.count == 1)
        send("UserPromptSubmit", .claude)
        send("StopFailure", .claude)
        send("SessionEnd", .claude)
        #expect(tracker.rows.first { $0.provider == .claude }?.state == .failed)
    }

    @Test func codexGroupsByWaitAgeAndRetainsJustTheMark() {
        send("PermissionRequest", session: "older")
        advance(0.04)
        send("PermissionRequest", session: "newer", owner: 45)
        advance(0.31)
        advance(0.09)
        #expect(input.alerts.count == 1)
        #expect(input.alerts.first?.0 == ["older", "newer"])
        #expect(input.alerts.first?.1 == true)
        send("PermissionRequest", session: "older")
        advance(300)
        #expect(input.alerts.count == 1)
        #expect(tracker.rows.allSatisfy { $0.state == .waiting })
        advance(302)
        #expect(input.alerts.count == 1)
        #expect(tracker.rows.first?.detail.contains("Quiet for 10 min") == true)
        tracker.disconnect(.codex)
        #expect(tracker.rows.isEmpty)
    }

    @Test func longCodexCommandCannotHideALaterPermissionInTheSameTurn() {
        send("UserPromptSubmit", turn: "turn")
        send("PreToolUse", tool: "exec_command", request: "server", turn: "turn")
        send("PermissionRequest", tool: "exec_command", turn: "turn")
        advance(0.31)
        advance(0.10)
        #expect(input.alerts.count == 1)
        let original = tracker.rows.first?.since
        advance(0.59)
        send("PermissionRequest", tool: "exec_command", turn: "turn")
        #expect(tracker.rows.first?.since == original)
        advance(0.31)
        advance(0.10)
        #expect(input.alerts.count == 1)
        send("PreToolUse", tool: "exec_command", request: "build", turn: "turn")
        let start = input.time
        send("PermissionRequest", tool: "exec_command", turn: "turn")
        advance(0.31)
        advance(0.10)
        #expect(tracker.rows.first?.since == start)
        #expect(input.alerts.map { $0.1 } == [true, true])
        send("PostToolUse", tool: "exec_command", request: "server", turn: "turn")
        #expect(tracker.rows.first?.state == .waiting)
        send("PostToolUse", tool: "exec_command", request: "build", turn: "turn")
        #expect(tracker.rows.first?.state == .working)
    }

    @Test func newAnonymousRequestAfterOpenGetsAFreshMark() throws {
        send("PreToolUse", tool: "Bash", request: "first")
        send("PermissionRequest", tool: "Bash")
        advance(0.31)
        advance(0.09)
        tracker.didOpen(try #require(tracker.rows.first))
        #expect(tracker.rows.first?.state == .working)
        send("PreToolUse", tool: "Bash", request: "second")
        send("PermissionRequest", tool: "Bash")
        advance(0.31)
        advance(0.09)
        #expect(tracker.rows.first?.state == .waiting && input.alerts.count == 2)
        send("PostToolUse", tool: "Bash", request: "first")
        #expect(tracker.rows.first?.state == .waiting)
        send("PostToolUse", tool: "Bash", request: "second")
        #expect(tracker.rows.first?.state == .working)
    }

    @Test func nonTerminalChildDoesNotResolveAWait() {
        send("PermissionRequest", tool: "exec_command")
        advance(0.4)
        input.pids.insert(100)
        advance(0.2)
        advance(0.2)
        #expect(tracker.rows.first?.state == .waiting)
    }

    @Test func commandNeedsAStableNewChildAndUnsharedOwner() {
        send("PermissionRequest", tool: "exec_command", tty: "/dev/ttys001")
        advance(0.4)
        input.pids = [99, 100]
        advance(0.2)
        #expect(tracker.rows.first?.state == .waiting)
        input.pids = [99, 101]
        advance(0.2)
        #expect(tracker.rows.first?.state == .waiting)
        advance(0.2)
        #expect(tracker.rows.first?.detail == "Running a command")
        send("UserPromptSubmit", session: "shared")
        send("PermissionRequest", tool: "exec_command")
        input.pids.insert(105)
        advance(0.4)
        advance(0.4)
        #expect(tracker.rows.first?.state == .waiting)
    }

    @Test func helperSubmissionAfterParentStopDoesNotRestartTurn() {
        send("UserPromptSubmit")
        send("SubagentStart", helper: "child")
        send("PermissionRequest")
        send("PreToolUse", tool: "Read", helper: "child")
        advance(0.4)
        #expect(tracker.rows.first?.state == .waiting)
        advance(61)
        send("Stop")
        send("UserPromptSubmit", helper: "child")
        #expect(tracker.rows.first?.state == .working)
        #expect(tracker.rows.first?.detail.contains("1 helper") == true)
        #expect(tracker.rows.first?.title == "Fix it")
        #expect(input.finishes.isEmpty)
        send("SubagentStop", helper: "child")
        #expect(input.finishes.count == 1)
        #expect(tracker.rows.first?.state == .finished)
        advance(10)
        #expect(abs((tracker.rows.first?.elapsed ?? 0) - 61.4) < 0.001)
        send("UserPromptSubmit")
        advance(60)
        send("Stop")
        #expect(input.finishes.count == 1)
    }

    @Test func taskDetailAndOwnerDeathWithoutFinalHook() {
        send("UserPromptSubmit", .claude)
        send("TaskCreated", .claude, task: "a")
        send("TaskCreated", .claude, task: "b")
        send("TaskCompleted", .claude, task: "a")
        send("PreToolUse", .claude, tool: "Edit")
        #expect(tracker.rows.first?.detail == "Editing files · 1 of 2 steps")
        input.identity = 2
        advance(1)
        #expect(tracker.rows.first?.state == .stopped)
        #expect(input.requests.count == 1)
        advance(60)
        #expect(tracker.rows.isEmpty)
    }

    @Test func theAgentsOwnListGivesItsStepsAndNothingIsGuessed() {
        send("UserPromptSubmit")
        #expect(tracker.rows.first?.steps == nil)
        send("PostToolUse", steps: .init(done: 3, total: 7))
        #expect(tracker.rows.first?.steps == .init(done: 3, total: 7))
        #expect(tracker.rows.first?.detail == "Working · 3 of 7 steps")
        send("PreToolUse", tool: "Edit", request: "a")
        #expect(tracker.rows.first?.detail == "Editing files · 3 of 7 steps")
        // A helper has a list of its own.
        send("PostToolUse", helper: "h", steps: .init(done: 1, total: 2))
        #expect(tracker.rows.first?.steps == .init(done: 3, total: 7))
        // Emptied by the agent.
        send("PostToolUse", steps: .init(done: 0, total: 0))
        #expect(tracker.rows.first?.steps == nil && tracker.rows.first?.detail.contains("steps") == false)
        send("PostToolUse", steps: .init(done: 7, total: 7))
        send("Stop")
        // A new prompt is new work.
        send("UserPromptSubmit")
        #expect(tracker.rows.first?.steps == nil)
    }

    @Test func aDeletedTaskNoLongerCounts() {
        send("UserPromptSubmit", .claude)
        for id in ["a", "b", "c"] { send("TaskCreated", .claude, task: id) }
        send("TaskCompleted", .claude, task: "a")
        #expect(tracker.rows.first?.steps == .init(done: 1, total: 3))
        send("PostToolUse", .claude, task: "c", removed: true)
        #expect(tracker.rows.first?.steps == .init(done: 1, total: 2))
    }

    @Test func aCommandThatDoesNotEndIsNamedAfterAMinuteAndNeverCalledAnApproval() {
        send("UserPromptSubmit")
        send("PreToolUse", tool: "Bash", request: "a", command: "npm install")
        advance(59)
        #expect(tracker.rows.first?.detail == "Running a command")
        advance(1)
        #expect(tracker.rows.first?.detail == "Command not finished: npm install")
        #expect(tracker.rows.first?.state == .working && input.alerts.isEmpty)
        send("PostToolUse", tool: "Bash", request: "a")
        #expect(tracker.rows.first?.detail == "Working")
        // Without a known name.
        send("PreToolUse", tool: "Bash", request: "b")
        advance(61)
        #expect(tracker.rows.first?.detail == "Command not finished")
    }

    @Test func onlyACommandThatIsStillTheLastNewsCountsAsUnfinished() {
        send("UserPromptSubmit")
        send("PreToolUse", tool: "Bash", request: "a", command: "npm install")
        advance(5)
        // Refused without a word from the agent, which went on with this.
        send("PreToolUse", tool: "Read", request: "b")
        send("PostToolUse", tool: "Read", request: "b")
        advance(70)
        #expect(tracker.rows.first?.detail == "Working")
        // Other tools may take long too, but they are no command.
        send("PreToolUse", tool: "WebFetch", request: "c")
        advance(70)
        #expect(tracker.rows.first?.detail == "Searching the web")
        // An approval that the agent does report stays what it is.
        send("PreToolUse", tool: "Bash", request: "d", command: "git push")
        send("PermissionRequest", tool: "Bash", request: "d")
        advance(70)
        #expect(tracker.rows.first?.state == .waiting && tracker.rows.first?.detail.contains("not finished") == false)
    }

    @Test func claudeConfirmationIsSessionSpecificAndStaleRepliesAreDiscarded() throws {
        send("PermissionRequest", .claude)
        advance(0.07)
        try listing("waiting", session: "other")
        advance(0.2)
        #expect(tracker.rows.first?.state == .working)
        advance(0.04)
        #expect(tracker.rows.first?.state == .waiting)
        advance(0.1)
        #expect(input.alerts.count == 1)
        send("PostToolUse", .claude)
        #expect(tracker.rows.first?.state == .working)
        input.alerts.removeAll()
        send("PermissionRequest", .claude)
        advance(0.07)
        send("Stop", .claude)
        try listing("waiting")
        #expect(tracker.rows.first?.state == .finished)
        #expect(input.alerts.isEmpty)
    }

    private func confirmedClaudeCommand() throws {
        send("PreToolUse", .claude, tool: "Bash", request: "command")
        // The real permission hook omits the call ID.
        send("PermissionRequest", .claude, tool: "Bash")
        advance(0.07)
        try listing("waiting", reason: "permission prompt")
        advance(0.21)
        #expect(tracker.rows.first?.state == .waiting && input.alerts.count == 1)
    }

    @Test func parallelClaudeToolChecksTheListOnBothStartAndFinish() throws {
        try confirmedClaudeCommand()
        let since = tracker.rows.first?.since
        advance(0.8)
        send("PreToolUse", .claude, tool: "Read", request: "parallel")
        #expect(tracker.rows.first?.state == .waiting)
        try listing("waiting", reason: "permission prompt")
        advance(0.21)
        #expect(tracker.rows.first?.since == since)
        #expect(tracker.rows.first?.detail == "Wants to run a command")
        send("PostToolUse", .claude, tool: "Read", request: "parallel")
        #expect(tracker.rows.first?.state == .waiting)
        try listing("busy")
        #expect(tracker.rows.first?.state == .working)
        #expect(input.alerts.count == 1)
    }

    @Test(arguments: ["PreToolUse", "PostToolUse"], [true, false])
    func parallelClaudeToolClearsOnMissingSessionOrFailedList(event: String, failed: Bool) throws {
        try confirmedClaudeCommand()
        advance(0.8)
        send(event, .claude, tool: "Read", request: "parallel")
        #expect(tracker.rows.first?.state == .waiting)
        if failed {
            let reply = try #require(input.requests.first)
            input.requests.removeFirst()
            reply(nil)
        } else {
            try listing("waiting", session: "other")
        }
        #expect(tracker.rows.first?.state == .working)
        advance(3)
        #expect(input.requests.isEmpty && input.alerts.count == 1)
    }

    @Test func parallelClaudeToolHonorsEarlyBusyGraceAndSameToolFinish() throws {
        try confirmedClaudeCommand()
        send("PreToolUse", .claude, tool: "Read", request: "parallel")
        try listing("busy")
        advance(0.71)
        #expect(tracker.rows.first?.state == .waiting && input.requests.isEmpty)
        advance(0.02)
        try listing("waiting", reason: "permission prompt")
        #expect(tracker.rows.first?.state == .waiting && input.alerts.count == 1)
        send("PostToolUse", .claude, tool: "Bash", request: "command")
        #expect(tracker.rows.first?.state == .working && input.requests.isEmpty)
    }

    @Test func claudeParallelCheckIsScopedAndConsumedOnlyOnce() throws {
        try confirmedClaudeCommand()
        send("PreToolUse", .claude, tool: "Read", helper: "child", request: "read")
        send("PostToolUse", .claude, tool: "Read", helper: "child", request: "read")
        #expect(input.requests.isEmpty)
        send("PreToolUse", .claude, tool: "Read", request: "read")
        try listing("waiting", reason: "permission prompt")
        advance(2.01)
        try listing("busy", session: "other")
        #expect(tracker.rows.first?.state == .waiting)
        // The completion omits the name. The original call ID still
        // identifies it as a different tool, so request a fresh listing.
        send("PostToolUse", .claude, request: "read")
        advance(0.21)
        try listing("busy")
        #expect(tracker.rows.first?.state == .working)
    }

    @Test func earlierClaudePollCannotSettleANewerParallelToolCheck() throws {
        try confirmedClaudeCommand()
        advance(2)
        #expect(input.requests.count == 1)
        send("PreToolUse", .claude, tool: "Read", request: "parallel")
        try listing("busy") // Sampled before the Read hook.
        #expect(tracker.rows.first?.state == .waiting)
        advance(0.21)
        try listing("waiting", reason: "permission prompt")
        #expect(tracker.rows.first?.state == .waiting && input.alerts.count == 1)
    }

    @Test func claudeMissingListFailsOverWithoutLosingAnExistingMark() throws {
        send("PermissionRequest", .claude, tool: "Bash")
        advance(0.07)
        #expect(input.owners == [.init(pid: 44, birth: 1)])
        let failed = try #require(input.requests.first)
        input.requests.removeFirst()
        failed(nil)
        advance(0.229)
        #expect(tracker.rows.first?.state == .working)
        advance(0.002)
        #expect(tracker.rows.first?.state == .waiting)
        advance(0.1)
        #expect(input.alerts.count == 1)
        advance(2)
        let missing = try #require(input.requests.first)
        input.requests.removeFirst()
        missing([:])
        #expect(tracker.rows.first?.state == .waiting)
        // Without its list and without a known app, nobody can tell whether it
        // still waits. The mark stays, but it doesn't call again.
        tracker.lastInput = { [input] in input.time }
        advance(301)
        #expect(input.alerts.count == 1 && tracker.rows.first?.state == .waiting)
        send("PermissionDenied", .claude, tool: "Bash")
        #expect(tracker.rows.first?.state == .working)
    }

    @Test func claudeMissingOrSlowListStillHonorsLaterEvents() throws {
        send("PermissionRequest", .claude)
        advance(0.07)
        let failed = try #require(input.requests.first)
        input.requests.removeFirst()
        failed(nil)
        advance(0.17)
        send("PermissionDenied", .claude)
        advance(0.5)
        #expect(input.alerts.isEmpty)
        send("PermissionRequest", .claude)
        advance(0.07)
        advance(0.25)
        advance(0.09)
        #expect(input.alerts.count == 1)
        send("Stop", .claude)
        try listing("waiting")
        #expect(tracker.rows.first?.state == .finished)
    }

    @Test func laggingClaudeListingGetsANewSampleBeforeClearing() throws {
        send("PermissionRequest", .claude)
        advance(0.07)
        try listing("busy")
        advance(0.92)
        #expect(input.alerts.isEmpty && input.requests.isEmpty)
        #expect(tracker.rows.first?.state == .working)
        advance(0.02)
        try listing("waiting")
        advance(0.09)
        #expect(input.alerts.count == 1 && tracker.rows.first?.state == .waiting)
        send("PostToolUse", .claude)
        advance(0.3)
        send("PermissionRequest", .claude)
        advance(0.07)
        try listing("busy")
        advance(0.94)
        try listing("idle")
        advance(3)
        #expect(tracker.rows.first?.state == .working)
        #expect(input.requests.isEmpty && input.alerts.count == 1)
    }

    @Test func claudeExecutableFallbackOnlyUsesMatchingNativeClients() {
        let owner = AgentMonitor.Owner(pid: getpid(), birth: 99)
        #expect(AgentMonitor.executable(owner) == nil)
        let binary = "/example/Claude/cli/claude"
        let versioned = "/example/claude/versions/2.1.353"
        for candidate in [binary, versioned, "/tmp/bin/sh", "/tmp/claude/versions/not-a-version"] {
            let result = ClaudeStatus.executable(owners: [owner], resolve: { _ in candidate },
                                                 available: { $0 == candidate })
            #expect(result == ([binary, versioned].contains(candidate) ? candidate : nil))
        }
        let standard = ClaudeStatus.executable(owners: [owner], resolve: { _ in binary },
                                               available: { $0 == "/opt/homebrew/bin/claude" || $0 == binary })
        #expect(standard == "/opt/homebrew/bin/claude")
    }

    @Test func claudeRefreshAndWake() throws {
        send("PermissionRequest", .claude, tool: "Bash")
        advance(0.07)
        #expect(input.alerts.isEmpty)
        try listing("waiting", reason: "permission prompt")
        advance(0.1)
        #expect(input.alerts.count == 1)
        #expect(tracker.rows.first?.detail == "Wants to run a command")
        advance(1.89)
        #expect(input.requests.isEmpty)
        advance(0.02)
        try listing("waiting")
        advance(120)
        try listing("waiting")
        advance(9.9)
        #expect(input.requests.isEmpty)
        advance(0.2)
        tracker.sleep()
        try listing("busy")
        tracker.wake()
        try listing("waiting")
        #expect(tracker.rows.first?.detail == "Has a question")
        advance(10)
        try listing("busy")
        #expect(tracker.rows.first?.state == .working)
        #expect(input.alerts.count == 1)
        send("Notification", .claude, reason: "idle_prompt")
        #expect(tracker.rows.first?.state == .finished)
    }

    @Test func decodeOnlyStatusAndNeverPublishListingFields() {
        let fixture = #"[{"sessionId":"abc","status":"waiting","waitingFor":"dialog","title":"ignored"}]"#
        #expect(ClaudeStatus.parse(Data(fixture.utf8))?["abc"]?.waitingFor == "dialog")
        #expect(ClaudeStatus.parse(Data("malformed".utf8)) == nil)
        #expect(AgentMonitor.birth(0) == nil)
        #expect(AgentMonitor.birth(getpid()) != nil)
    }

    @Test func ownerlessActivityExpiresInsteadOfGuessingExit() {
        send("UserPromptSubmit", owner: 0)
        advance(599)
        #expect(tracker.rows.first?.state == .working)
        advance(1)
        #expect(tracker.rows.isEmpty)
    }

    @Test func asynchronousCodexHooksKeepTheWaitAndEnrichTheTitle() {
        for order in ["toolFirst", "requestFirst"] {
            if order == "toolFirst" { send("PreToolUse", tool: "exec_command", request: "call", turn: order) }
            send("PermissionRequest", tool: "exec_command", turn: order)
            advance(0.001)
            send("SessionStart")
            send("UserPromptSubmit", turn: order)
            if order == "requestFirst" { send("PreToolUse", tool: "exec_command", request: "call", turn: order) }
            advance(0.31)
            #expect(tracker.rows.first?.state == .waiting)
            #expect(tracker.rows.first?.title == "Fix it")
            send("PostToolUse", tool: "exec_command", request: "other", turn: order)
            #expect(tracker.rows.first?.state == .waiting)
            send("PostToolUse", tool: "exec_command", request: "call", turn: order)
            #expect(tracker.rows.first?.state == .working)
            send("Stop", turn: order)
        }
        send("UserPromptSubmit", turn: "toolFirst")
        #expect(tracker.rows.first?.state == .finished)
    }

    @Test func concurrentHookWritersMayReverseTimestampOrderWithinATurn() {
        send("UserPromptSubmit", turn: "A")
        let packet = AgentPacket(provider: .codex, session: "main", event: "PermissionRequest",
                                 at: input.time.addingTimeInterval(-0.003), owner: 44, tool: "Bash", turn: "A")
        tracker.receive(packet)
        advance(0.04)
        #expect(tracker.rows.first?.state == .working)
        advance(0.28)
        #expect(tracker.rows.first?.state == .waiting)
        send("PostToolUse", tool: "Bash", turn: "A")
        tracker.receive(packet)
        advance(0.5)
        #expect(tracker.rows.first?.state == .working)
    }

    @Test func keyedCodexWaitTracksItsOwnCallInEitherCompletionOrder() {
        for first in ["A", "B"] {
            send("UserPromptSubmit", turn: first)
            send("PreToolUse", tool: "Bash", request: "A")
            send("PermissionRequest", tool: "Bash", request: "A")
            send("PreToolUse", tool: "Bash", request: "B")
            advance(0.31)
            #expect(tracker.rows.first?.state == .waiting)
            send("PostToolUse", tool: "Bash", request: first)
            #expect(tracker.rows.first?.state == (first == "B" ? .waiting : .working))
            send("PostToolUse", tool: "Bash", request: first == "B" ? "A" : "B")
            #expect(tracker.rows.first?.state == .working)
        }
    }

    @Test func anonymousCodexWaitEndsOnlyWithTheLastCallOfItsTool() {
        for first in ["A", "B"] {
            send("UserPromptSubmit", turn: first)
            send("PreToolUse", tool: "Bash", request: "A")
            send("PreToolUse", tool: "Bash", request: "B")
            send("PermissionRequest", tool: "Bash")
            send("PreToolUse", tool: "Read", request: "C")
            advance(0.31)
            send("PostToolUse", tool: "Read", request: "C")
            #expect(tracker.rows.first?.state == .waiting)
            send("PostToolUse", tool: "Bash", request: first)
            #expect(tracker.rows.first?.state == .waiting)
            send("PostToolUse", tool: "Bash", request: first == "B" ? "A" : "B")
            #expect(tracker.rows.first?.state == .working)
        }
    }

    @Test func parallelWaitsAndAReorderedCompletionAreIndependent() {
        send("UserPromptSubmit", turn: "A")
        send("PreToolUse", tool: "request_user_input", request: "q")
        send("PreToolUse", tool: "Bash", request: "cmd")
        send("PermissionRequest", tool: "Bash", request: "cmd")
        advance(0.31)
        send("PostToolUse", tool: "request_user_input", request: "q")
        #expect(tracker.rows.first?.detail == "Wants to run a command")
        tracker.receive(.init(provider: .codex, session: "main", event: "PostToolUse",
                              at: input.time.addingTimeInterval(-0.01), owner: 44, tool: "Bash",
                              request: "cmd", turn: "A"))
        #expect(tracker.rows.first?.state == .working)
    }

    @Test func preserveDescriptiveTitlesAcrossShortOrReorderedFollowups() {
        func packet(_ title: String, _ turn: String) -> AgentPacket {
            .init(provider: .codex, session: "main", event: "UserPromptSubmit", at: input.time,
                  owner: 44, title: title, turn: turn)
        }
        tracker.receive(packet("Make it better", "1"))
        send("Stop", turn: "1")
        tracker.receive(packet("next", "2"))
        #expect(tracker.rows.first?.title == "Make it better")
        send("Stop", turn: "2")
        send("PreToolUse", tool: "Read", turn: "3")
        tracker.receive(packet("yes  please", "3"))
        #expect(tracker.rows.first?.title == "Make it better")
        tracker.receive(packet("Investigate this regression", "4"))
        #expect(tracker.rows.first?.title == "Investigate this regression")
    }

    @Test func lateToolHooksCannotReopenAnAnsweredRequest() {
        send("PostToolUse", tool: "exec_command", request: "x", turn: "A")
        send("UserPromptSubmit", turn: "A")
        send("PreToolUse", tool: "exec_command", request: "x", turn: "A")
        send("PermissionRequest", tool: "exec_command", turn: "A")
        advance(0.5)
        send("PermissionRequest", tool: "exec_command", request: "x", turn: "A")
        send("PostToolUse", tool: "request_user_input", request: "y", turn: "A")
        send("PreToolUse", tool: "request_user_input", request: "y", turn: "A")
        advance(0.5)
        advance(0.1)
        #expect(input.alerts.isEmpty)
        #expect(tracker.rows.first?.state == .working)
    }

    @Test func openCodePermissionClearsOnTheReplyAndASecondOneStays() {
        send("UserPromptSubmit", .opencode)
        send("PreToolUse", .opencode, tool: "Bash", request: "call_1")
        send("PermissionRequest", .opencode, tool: "Bash", request: "per_1")
        send("PermissionRequest", .opencode, tool: "Edit", request: "per_2")
        advance(0.4)
        #expect(tracker.rows.first?.state == .waiting)
        send("PostToolUse", .opencode, tool: "Bash", request: "per_1")
        advance(0.4)
        #expect(tracker.rows.first?.state == .waiting)
        #expect(tracker.rows.first?.detail == "Needs approval")
        // Looking at it isn't an answer. OpenCode reports the real one.
        tracker.didOpen(tracker.rows[0])
        #expect(tracker.rows.first?.state == .waiting)
        send("PostToolUse", .opencode, tool: "Edit", request: "per_2")
        #expect(tracker.rows.first?.state == .working)
        advance(1)
        send("Stop", .opencode)
        #expect(tracker.rows.first?.state == .finished)
        #expect(input.requests.isEmpty)
    }

    @Test func openCodeHelpersKeepTheTurnOpen() {
        send("UserPromptSubmit", .opencode)
        send("SubagentStart", .opencode, helper: "ses_child")
        send("PermissionRequest", .opencode, tool: "Bash", helper: "ses_child", request: "per_1")
        advance(0.4)
        #expect(tracker.rows.count == 1 && tracker.rows.first?.state == .waiting)
        send("PostToolUse", .opencode, tool: "Bash", helper: "ses_child", request: "per_1")
        send("SubagentStop", .opencode, helper: "ses_child")
        #expect(tracker.rows.first?.state == .working)
        send("Interrupt", .opencode)
        #expect(tracker.rows.first?.state == .stopped)
    }

    /// ZCode says nothing between the approval and the end of the command.
    @Test func zcodeWaitClearsWhenOpenedOrWhenTheToolEnds() {
        send("UserPromptSubmit", .zcode, turn: "a")
        send("PreToolUse", .zcode, tool: "Bash", request: "call_1", turn: "a")
        send("PermissionRequest", .zcode, tool: "Bash", request: "call_1", turn: "a")
        advance(0.4)
        #expect(tracker.rows.first?.detail == "Wants to run a command")
        tracker.didOpen(tracker.rows[0])
        #expect(tracker.rows.first?.state == .working)
        send("PostToolUse", .zcode, tool: "Bash", request: "call_1", turn: "a")
        send("PermissionRequest", .zcode, tool: "Edit", request: "call_2", turn: "a")
        advance(0.4)
        #expect(tracker.rows.first?.state == .waiting)
        send("PostToolUseFailure", .zcode, tool: "Edit", request: "call_2", turn: "a")
        #expect(tracker.rows.first?.state == .working)
    }

    @Test func zcodeHooksThatOvertakeEachOtherStillCount() {
        send("PreToolUse", .zcode, tool: "Bash", request: "call_1", turn: "a")
        let start = input.time
        tracker.receive(.init(provider: .zcode, session: "main", event: "UserPromptSubmit",
                              at: start.addingTimeInterval(-0.05), owner: 44, title: "Fix it", turn: "a"))
        #expect(tracker.rows.count == 1 && tracker.rows.first?.title == "Fix it")
    }

    /// It has no hook for a stopped turn, and its app stays open.
    @Test func zcodeTurnWithoutNewsForAnHourEnds() {
        send("UserPromptSubmit", .zcode)
        advance(3_500)
        #expect(tracker.rows.first?.state == .quiet)
        advance(200)
        #expect(tracker.rows.first?.state == .stopped)
        send("UserPromptSubmit", .codex)
        advance(3_700)
        #expect(tracker.rows.first { $0.provider == .codex }?.state == .working)
    }
}
