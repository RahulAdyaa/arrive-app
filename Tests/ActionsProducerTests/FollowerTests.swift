import Foundation
import HubCore
import Security
import Testing
@testable import ArriveActions

private let target = RunTarget("Octo-Org/sample_app", "30433642")!

private func fixture(_ name: String) throws -> Data {
    let path = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try Data(contentsOf: path)
}

private func page(_ status: Int, _ headers: [String: String] = [:], data: Data = Data()) -> Page {
    Page(http: HTTPURLResponse(url: target.endpoint, statusCode: status, httpVersion: "HTTP/1.1",
                               headerFields: headers)!, body: data)
}

private func run(_ name: String, headers: [String: String] = [:]) throws -> Page {
    page(200, headers, data: try fixture(name))
}

/// A scripted, offline transport. A spurious request fails the test.
private final class Replay {
    var replies: [Page]
    var tags = [String?]()
    var frames = [Activity]()
    var delays = [TimeInterval]()
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    var now = Replay.start
    var awake: TimeInterval = 0
    var requestTimes = [TimeInterval]()
    var onWait: ((Replay) -> Void)?
    var droppedHeartbeat: Int?
    var receivedTimes: [TimeInterval] { frames.map { $0.updatedAt.timeIntervalSince(Self.start) } }
    var networkErrors = 0
    var missedAcks = 0

    init(_ replies: [Page]) { self.replies = replies }

    var publicWatcher: Follower {
        var follower = watcher
        follower.isPublic = true
        return follower
    }

    var watcher: Follower {
        Follower(target: target, get: { tag in
            self.tags.append(tag)
            self.requestTimes.append(self.now.timeIntervalSince(Self.start))
            if self.networkErrors > 0 {
                self.networkErrors -= 1
                throw URLError(.timedOut)
            }
            return try #require(self.replies.isEmpty ? nil : self.replies.removeFirst())
        }, publish: { job in
            if job.seq == self.droppedHeartbeat { throw URLError(.networkConnectionLost) }
            let encoded = try JSONEncoder().encode(job)
            self.frames.append(try Wire.decodeActivity(encoded, source: "github.actions"))
            if self.missedAcks > 0 {
                self.missedAcks -= 1
                throw URLError(.cannotConnectToHost)
            }
        }, clock: {
            WatchTime(continuous: self.now.timeIntervalSince(Self.start), awake: self.awake)
        }, now: { self.now }, sleep: { seconds in
            self.delays.append(seconds)
            self.now.addTimeInterval(seconds)
            self.awake += seconds
            self.onWait?(self)
        })
    }
}

struct FollowerTests {
    @Test func restrictedEndpointAndPrivateSession() throws {
        let request = target.request(etag: nil, credential: nil)
        #expect(target.repository == "octo-org/sample_app")
        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "https://api.github.com/repos/Octo-Org/sample_app/actions/runs/30433642")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "X-GitHub-Api-Version") != nil)
        let session = GitHub.session()
        defer { session.invalidateAndCancel() }
        #expect(session.configuration.urlCache == nil)
        #expect(session.configuration.httpCookieStorage == nil)
        #expect(session.configuration.urlCredentialStorage == nil)
        for repo in ["", "x", "a/../c", "org/..", "a/b?x", "a/b#c", "a/%2F", "a@b/repo", "a/b\n"] {
            #expect(RunTarget(repo, "1") == nil)
        }
        for id in ["", "-1", "0", "1/attempts", "2?x=3", "1\n", "1.5"] {
            #expect(RunTarget("org/repo", id) == nil)
        }
    }

    @Test func keychainLookupIsReadOnlyAndScopedToThisRepository() throws {
        // No calls to Security or the network. Generate throwaway bytes in memory.
        let sample = UUID().uuidString
        let result = try target.keychainPassword { query in
            let lookup = query as NSDictionary
            #expect(lookup[kSecAttrAccount] as? String == "octo-org/sample_app")
            #expect(lookup[kSecAttrService] as? String == "local.arrive.github-actions")
            #expect(lookup[kSecClass] as? String == kSecClassGenericPassword as String)
            #expect(lookup[kSecReturnData] as? Bool == true)
            return Data(sample.utf8)
        }
        let request = target.request(etag: "v1", credential: result)
        let configured = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + sample
        #expect(configured)
        #expect(request.url == target.endpoint && request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "If-None-Match") == "v1")
        for invalid: Data? in [nil, Data(), Data([1, 2, 3]), Data("bad\nfield".utf8)] {
            #expect(throws: FollowError.keychain) { try target.keychainPassword { _ in invalid } }
        }
    }

    @Test func neverFollowsRedirects() throws {
        let session = GitHub.session()
        defer { session.invalidateAndCancel() }
        let request = target.request(etag: nil, credential: nil)
        let task = session.dataTask(with: request) // Suspended throughout.
        defer { task.cancel() }
        let delegate = try #require(session.delegate as? GitHub)
        let redirected = URLRequest(url: try #require(URL(string: "https://example.invalid/")))
        var denied = false
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: page(302).http,
                            newRequest: redirected) { denied = $0 == nil }
        #expect(denied)
    }

    @Test func conditionalPollConfirmsUnchangedRunAndPreservesIdentity() async throws {
        let etag = #""weak-value""#
        let replay = try Replay([run("queued"), run("in_progress", headers: ["ETag": etag]),
                                 page(304), run("success")])
        let outcome = try await replay.watcher.follow()
        #expect(outcome == .succeeded)
        #expect(replay.tags == [nil, nil, etag, etag])
        #expect(replay.delays == [5, 5, 5])
        #expect(replay.frames.map(\.seq) == [1, 2, 3, 4])
        #expect(replay.frames.map(\.state) == [.running, .running, .running, .succeeded])
        #expect(Set(replay.frames.map(\.id)).count == 1)
        #expect(Set(replay.frames.map(\.startedAt)).count == 1)
        #expect(Set(replay.frames.map(\.updatedAt)).count == 4)
        #expect(replay.frames.allSatisfy {
            $0.title == "sample_app · Build" && $0.progress == nil && $0.eta == nil && $0.action == nil
        })
    }

    @Test func publicWatcherUsesLocalHeartbeatsAndRevalidatesEvery75Seconds() async throws {
        let replay = try Replay([run("queued", headers: ["ETag": "v1"]), page(304), run("success")])
        let outcome = try await replay.publicWatcher.follow()
        #expect(outcome == .succeeded)
        #expect(replay.requestTimes == [0, 75, 150])
        #expect(replay.tags == [nil, "v1", "v1"])
        #expect(replay.receivedTimes == [0, 10, 20, 30, 40, 50, 60, 70,
                                         75, 85, 95, 105, 115, 125, 135, 145, 150])
        #expect(replay.frames.map(\.seq) == Array(1...17))
        #expect(replay.frames.allSatisfy { $0.title == "sample_app · Build" })
        #expect(replay.frames.dropLast().allSatisfy { $0.state == .running })
        #expect(replay.frames.last?.state == .succeeded)
        var hub = HubStore()
        for (job, time) in zip(replay.frames, replay.receivedTimes) {
            let lost = hub.tick(now: time)
            #expect(!lost)
            let accepted = try hub.apply(job, now: time)
            #expect(accepted)
        }
        #expect(hub.records.count == 1 && !hub.hasLiveJobs)
    }

    @Test func publicRetriesDoNotBurnQuotaOrKeepStaleJobsAlive() async throws {
        let replay = try Replay([run("in_progress"), page(503),
                                 page(429, ["Retry-After": "160"]), run("completed-empty"), run("failure")])
        _ = try await replay.publicWatcher.follow()
        #expect(replay.requestTimes == [0, 75, 150, 310, 385])
        #expect(replay.receivedTimes == [0, 10, 20, 30, 40, 50, 60, 70, 385])
        #expect(replay.frames.last?.state == .failed)
        let unavailable = try Replay([run("success")])
        unavailable.networkErrors = 1
        _ = try await unavailable.publicWatcher.follow()
        #expect(unavailable.requestTimes == [0, 75])
        #expect(unavailable.receivedTimes == [75])
    }

    @Test func extendedResetDoesNotGenerateExtraHeartbeats() async throws {
        let replay = try Replay([run("queued", headers: ["X-RateLimit-Remaining": "0",
                                                        "X-RateLimit-Reset": "1800000250"]), run("success")])
        _ = try await replay.publicWatcher.follow()
        #expect(replay.requestTimes == [0, 251])
        #expect(replay.receivedTimes == [0, 10, 20, 30, 40, 50, 60, 70, 251])
    }

    @Test func publicTimeoutBoundsPollingAndBackoffWithoutInventingAnOutcome() async throws {
        let replay = try Replay(Array(repeating: run("in_progress"), count: 96))
        await #expect(throws: FollowError.publicTimeout) { try await replay.publicWatcher.follow() }
        #expect(replay.now.timeIntervalSince(Replay.start) == 7200)
        #expect(replay.requestTimes.count == 96)
        #expect(replay.requestTimes.filter { $0 < 3600 }.count == 48)
        #expect(replay.frames.allSatisfy { $0.state == .running })
        #expect(replay.receivedTimes.last == 7195)
        let limited = Replay([page(429, ["Retry-After": "10000"])])
        await #expect(throws: FollowError.publicTimeout) { try await limited.publicWatcher.follow() }
        #expect(limited.delays == [7200] && limited.frames.isEmpty)
    }

    @Test func wakeStallAndDisconnectNeedNewGitHubEvidence() async throws {
        let wake = try Replay([run("in_progress"), run("success")])
        wake.onWait = { replay in
            replay.now.addTimeInterval(2) // Sleep while awake time is paused.
            replay.onWait = nil
        }
        _ = try await wake.publicWatcher.follow()
        #expect(wake.receivedTimes == [0, 75])
        let stall = try Replay([run("queued"), run("success")])
        stall.onWait = { replay in
            replay.awake += 35
            replay.now.addTimeInterval(35)
            replay.onWait = nil
        }
        _ = try await stall.publicWatcher.follow()
        #expect(stall.receivedTimes == [0, 75])
        let lost = try Replay([run("in_progress"), run("success")])
        lost.droppedHeartbeat = 3
        _ = try await lost.publicWatcher.follow()
        #expect(lost.receivedTimes == [0, 10, 75])
        #expect(lost.frames.map(\.seq) == [1, 2, 4])
    }

    @Test func publicCancellationStopsBeforeAnotherBeat() async throws {
        let replay = try Replay([run("in_progress")])
        var watcher = replay.publicWatcher
        watcher.sleep = { _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) { try await watcher.follow() }
        #expect(replay.frames.map(\.state) == [.running])
    }

    @Test func labelsUseOnlySafeRepositoryAndWorkflowComponents() async throws {
        var json = try #require(JSONSerialization.jsonObject(with: fixture("success")) as? [String: Any])
        json["head_branch"] = "private-branch"
        json["display_title"] = "private commit message"
        for name: Any in ["CI", NSNull(), ".github/workflows/build.yml", "CI\u{202e}.txt"] {
            json["name"] = name
            let replay = try Replay([page(200, data: JSONSerialization.data(withJSONObject: json))])
            _ = try await replay.watcher.follow()
            let expected = (name as? String) == "CI" ? "sample_app · CI" : "GitHub Actions"
            #expect(replay.frames.map(\.title) == [expected])
        }
    }

    @Test func rerunUsesItsOwnStartWhileQueuedTimeStaysStable() async throws {
        let data = try fixture("in_progress")
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["run_attempt"] = 2
        json["run_started_at"] = "2020-01-23T19:33:08Z"
        let running = try page(200, data: JSONSerialization.data(withJSONObject: json))
        json["status"] = "completed"
        json["conclusion"] = "success"
        let rerun = try Replay([running, page(200, data: JSONSerialization.data(withJSONObject: json))])
        _ = try await rerun.watcher.follow()
        let expected = try #require(ISO8601DateFormatter().date(from: "2020-01-23T19:33:08Z"))
        #expect(rerun.frames.allSatisfy { $0.startedAt == expected })
    }

    @Test func terminalConclusionsAreExplicit() async throws {
        let states: [String: ActivityState] = [
            "success": .succeeded, "failure": .failed, "timed_out": .failed,
            "cancelled": .cancelled, "neutral": .cancelled, "skipped": .cancelled
        ]
        for (name, expected) in states {
            let replay = try Replay([run(name)])
            let state = try await replay.watcher.follow()
            #expect(state == expected)
            #expect(replay.frames.map(\.state) == [expected])
        }
    }

    @Test func incompleteConclusionDoesNotProduceAnOutcomeOrHeartbeat() async throws {
        let replay = try Replay([run("in_progress", headers: ["ETag": "v1"]),
                                 run("completed-empty"), run("failure")])
        _ = try await replay.watcher.follow()
        #expect(replay.frames.map(\.state) == [.running, .failed])
        #expect(replay.tags == [nil, "v1", nil])
        #expect(replay.delays == [5, 2])
        let stuck = try Replay(Array(repeating: run("completed-empty"), count: 6))
        await #expect(throws: FollowError.invalidResponse) { try await stuck.watcher.follow() }
        #expect(stuck.frames.isEmpty && stuck.delays.count == 5)
    }

    @Test func invalidOrUnrelatedResponsesDoNotSettleTheRun() async throws {
        let data = try fixture("success")
        for patch: [String: Any] in [["id": 99], ["status": "queued"], ["conclusion": "new_value"]] {
            var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            json.merge(patch) { _, new in new }
            let replay = try Replay([page(200, data: JSONSerialization.data(withJSONObject: json))])
            await #expect(throws: FollowError.invalidResponse) { try await replay.watcher.follow() }
            #expect(replay.frames.isEmpty)
        }
        for bad in [page(304), page(302), page(200, data: Data("{}".utf8))] {
            let replay = Replay([bad])
            await #expect(throws: FollowError.invalidResponse) { try await replay.watcher.follow() }
            #expect(replay.frames.isEmpty)
        }
        var rerun = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        rerun["run_attempt"] = 2
        let replay = try Replay([run("queued"), page(200, data: JSONSerialization.data(withJSONObject: rerun))])
        await #expect(throws: FollowError.attemptChanged) { try await replay.watcher.follow() }
        #expect(replay.frames.map(\.state) == [.running])
    }

    @Test func rateLimitHonorsBothDeadlinesWithoutStaleHeartbeats() async throws {
        let limit = page(403, ["Retry-After": "15", "X-RateLimit-Remaining": "0",
                               "X-RateLimit-Reset": "1800000090"])
        let replay = try Replay([run("queued"), limit, run("success")])
        _ = try await replay.watcher.follow()
        #expect(replay.delays == [5, 86])
        #expect(replay.frames.map(\.state) == [.running, .succeeded])
        let exhausted = try Replay([run("queued", headers: ["X-RateLimit-Remaining": "0",
                                                           "X-RateLimit-Reset": "1800000030"]),
                                    run("cancelled")])
        _ = try await exhausted.watcher.follow()
        #expect(exhausted.delays == [31])
    }

    @Test func secondaryLimitsBackOffAndStop() async throws {
        let secondary = page(403, data: Data(#"{"message":"You have exceeded a secondary rate limit."}"#.utf8))
        let replay = Replay([page(429, ["Retry-After": "12"]), secondary, page(429),
                             page(429), page(429), page(429)])
        await #expect(throws: FollowError.rateLimit) { try await replay.watcher.follow() }
        #expect(replay.delays == [12, 120, 240, 480, 960])
        #expect(replay.frames.isEmpty)
        for code in [401, 403, 404] {
            let denied = Replay([page(code)])
            await #expect(throws: FollowError.denied) { try await denied.watcher.follow() }
            #expect(denied.delays.isEmpty && denied.frames.isEmpty)
        }
    }

    @Test func intermittentErrorsDoNotInventStatus() async throws {
        let replay = try Replay([page(503), page(503, ["Retry-After": "500"]), run("failure")])
        replay.networkErrors = 1
        _ = try await replay.watcher.follow()
        #expect(replay.frames.map(\.state) == [.failed])
        #expect(replay.delays == [2, 4, 500])
    }

    @Test func lostFinalAckRetriesExactlyTheTerminalFrame() async throws {
        let replay = try Replay([run("success")])
        replay.missedAcks = 1
        _ = try await replay.watcher.follow()
        #expect(replay.frames.count == 2 && replay.frames.first == replay.frames.last)
        #expect(replay.tags.count == 1)
        let offline = try Replay([run("failure")])
        offline.missedAcks = 3
        await #expect(throws: FollowError.delivery) { try await offline.watcher.follow() }
        #expect(offline.frames.count == 3 && Set(offline.frames.map(\.seq)) == [1])
    }
}
