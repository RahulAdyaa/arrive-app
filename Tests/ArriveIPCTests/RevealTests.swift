import Darwin
import Foundation
import HubCore
import Testing
@testable import ArriveIPC

private let chromeSource = "chrome.downloads"

private func download(_ state: ActivityState = .succeeded, source: String = chromeSource,
                      action: String = "revealInFinder", seq: Int = 3, endedAt: Date? = nil) -> Activity {
    let now = Date()
    return Activity(source: source, id: UUID().uuidString.lowercased(), seq: seq, title: "Download",
                    state: state, startedAt: endedAt ?? now, updatedAt: now, action: ActivityAction(kind: action),
                    download: endedAt.map { DownloadInfo(isLarge: false, endedAt: $0) })
}

private final class RevealFixture {
    let paths: HubPaths
    let server: HubServer
    private let lock = NSLock()
    private let lost = DispatchSemaphore(value: 0)

    init() throws {
        paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-reveal-" + UUID().uuidString))
        try paths.pair(chromeSource)
        var store = HubStore()
        // Keep transport callbacks independent of the fixture's lifetime and
        // never retain the server through a callback.
        let lock = self.lock
        let lost = self.lost
        let changes = ChangeLog()
        log = changes
        server = HubServer(paths: paths, onReveal: { key, seq, available in
            lock.withLock {
                if available {
                    changes.routes[key] = seq
                } else {
                    changes.routes[key] = nil
                    changes.revoked.append(key)
                    lost.signal()
                }
            }
        }) { try store.apply($0, now: 0) }
        try server.start(wallClock: { lock.withLock { changes.now } })
    }

    private final class ChangeLog {
        var routes: [ActivityKey: Int] = [:]
        var revoked: [ActivityKey] = []
        var now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    }
    private let log: ChangeLog

    var active: [ActivityKey: Int] { lock.withLock { log.routes } }
    var now: Date {
        get { lock.withLock { log.now } }
        set { lock.withLock { log.now = newValue } }
    }

    func awaitRemoval(_ key: ActivityKey) throws {
        try #require(lost.wait(timeout: .now() + 2) == .success)
        #expect(lock.withLock { log.revoked.contains(key) && log.routes[key] == nil })
    }

    deinit {
        server.stop()
        try? FileManager.default.removeItem(at: paths.directory)
    }
}

@Test func revealUsesOnlyTheSessionThatSuppliedTheAcceptedCompletion() throws {
    let f = try RevealFixture()
    let job = download()
    var clicks = [String]()
    let original = HubClient(paths: f.paths, source: chromeSource) { id, seq in
        #expect(seq == job.seq)
        clicks.append(id)
    }
    let second = HubClient(paths: f.paths, source: chromeSource) { _, _ in
        Issue.record("The replaying connection received a click")
    }
    #expect(try original.send(job))
    #expect(try second.send(job) == false)
    #expect(f.active == [job.key: job.seq])
    f.server.reveal(job.key, seq: job.seq + 1)
    f.server.reveal(ActivityKey(source: "cli", id: job.id), seq: job.seq)
    f.server.reveal(job.key, seq: job.seq)
    // Force the invoke to arrive before a second activity's acknowledgment.
    let fd = try #require(original.connectedFileDescriptor)
    try LocalSocket.wait(fd, for: POLLIN, before: LocalSocket.now + 2)
    #expect(try original.send(download(.running)))
    #expect(clicks == [job.id])
    f.server.reveal(job.key, seq: job.seq)
    try original.readInvocation()
    #expect(clicks == [job.id, job.id])
    original.close()
    try f.awaitRemoval(job.key)
    #expect(original.connectedFileDescriptor == nil)
    f.server.reveal(job.key, seq: job.seq)
    #expect(try second.send(job) == false)
    #expect(f.active.isEmpty)
}

@Test func revealRequiresAConfirmedAdvertisedChromeJobAndCurrentCredential() throws {
    let f = try RevealFixture()
    let client = HubClient(paths: f.paths, source: chromeSource) { _, _ in
        Issue.record("An unauthorized action reached the producer")
    }
    let oneWay = HubClient(paths: f.paths, source: chromeSource)
    #expect(throws: HubError.self) { try oneWay.send(download()) }
    let cli = HubClient(paths: f.paths, source: "cli")
    #expect(try cli.send(download(source: "cli")))
    for job in [download(.running), download(.failed), download(.cancelled),
                download(action: "focusApp"), download(action: "unknown")] {
        #expect(try client.send(job))
        f.server.reveal(job.key, seq: job.seq)
    }
    #expect(f.active.isEmpty)
    let job = download()
    #expect(try client.send(job))
    #expect(f.active == [job.key: job.seq])
    try f.paths.revoke(chromeSource)
    f.server.reveal(job.key, seq: job.seq)
    try f.awaitRemoval(job.key)
    #expect(throws: HubError.self) { try client.readInvocation() }
    #expect(client.connectedFileDescriptor == nil)
}

@Test func revealExpiresByCompletionEvenWithOtherOffersOnTheSameConnection() throws {
    let f = try RevealFixture()
    let start = f.now
    let expired = download(endedAt: start.addingTimeInterval(-900))
    let expiring = download(endedAt: start.addingTimeInterval(-899))
    let legacy = download()
    var clicks = [String]()
    let client = HubClient(paths: f.paths, source: chromeSource) { id, _ in clicks.append(id) }
    // Accept delayed results without advertising an already expired action.
    #expect(try client.send(expired))
    #expect(f.active.isEmpty)
    #expect(try client.send(expiring))
    #expect(try client.send(legacy))
    #expect(f.active == [expiring.key: expiring.seq, legacy.key: legacy.seq])

    // Click at the deadline, without waiting for the maintenance timer.
    f.now = start.addingTimeInterval(1)
    f.server.reveal(expiring.key, seq: expiring.seq)
    f.server.reveal(legacy.key, seq: legacy.seq)
    try client.readInvocation()
    #expect(clicks == [legacy.id])
    try f.awaitRemoval(expiring.key)
    #expect(f.active == [legacy.key: legacy.seq])

    // A legacy offer starts its 15 minutes on receipt. No click or new
    // snapshot should be necessary to withdraw the button.
    f.now = start.addingTimeInterval(900)
    try f.awaitRemoval(legacy.key)
    #expect(f.active.isEmpty)
    #expect(try client.send(download(.running)))
}

@Test func revealRoutesAreBoundedAndKeepAnIdleConnectionAlive() throws {
    let f = try RevealFixture()
    let oldest = download(), latest = download()
    var clicks = [String]()
    let client = HubClient(paths: f.paths, source: chromeSource) { id, _ in clicks.append(id) }
    #expect(try client.send(oldest))
    for _ in 1..<RevealOffer.limit { try client.send(download()) }
    #expect(try client.send(latest))
    try f.awaitRemoval(oldest.key)
    #expect(f.active.count == RevealOffer.limit)
    f.server.reveal(oldest.key, seq: oldest.seq)
    f.server.reveal(latest.key, seq: latest.seq)
    try client.readInvocation()
    #expect(clicks == [latest.id])

    let fd = try LocalSocket.make()
    let session = Session(fd: fd, queue: DispatchQueue(label: "arrive.reveal-test"))
    session.readSource.activate()
    defer { session.readSource.cancel() }
    session.revealKeys.append(latest.key)
    #expect(!session.expired(at: session.lastFrameAt + 120))
    session.revealKeys.removeAll()
    #expect(session.expired(at: session.lastFrameAt + 120))
}

@Test func coalescedSocketRepliesStayVisibleToPoll() throws {
    var pair = [Int32](repeating: -1, count: 2)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    defer { pair.forEach { Darwin.close($0) } }
    try LocalSocket.configure(pair[0])
    let bytes = Data("{\"v\":1,\"type\":\"ack\"}\n{\"v\":1,\"type\":\"invoke\"}\n".utf8)
    let n = bytes.withUnsafeBytes { Darwin.send(pair[1], $0.baseAddress!, $0.count, 0) }
    try #require(n == bytes.count)
    let deadline = LocalSocket.now + 1
    #expect(try LocalSocket.readReply(pair[0], before: deadline)["type"] as? String == "ack")
    try LocalSocket.wait(pair[0], for: POLLIN, before: deadline)
    #expect(try LocalSocket.readReply(pair[0], before: deadline)["type"] as? String == "invoke")
}
