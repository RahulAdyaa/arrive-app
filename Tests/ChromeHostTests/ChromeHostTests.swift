import Foundation
import HubCore
import Testing
@testable import ArriveChromeHost

struct ChromeHostTests {
    private let id = "9d063a05-368d-4159-9b97-22d213d028ad"
    private let start = 1_790_000_000_123
    private var now: Date { Date(timeIntervalSince1970: Double(start + 10_000) / 1_000) }

    private var snapshot: [String: Any] {
        [
            "v": 1, "type": "download", "id": id, "seq": 7,
            "startedAt": start, "updatedAt": start + 10_000, "state": "in_progress",
            "bytesReceived": 320, "totalBytes": 500, "eta": start + 20_000,
            "paused": false, "canResume": false, "cancelled": false, "exists": true
        ]
    }

    private func activity(_ changes: [String: Any] = [:]) throws -> Activity {
        let payload = snapshot.merging(changes) { _, new in new }
        return try Download.activity(JSONSerialization.data(withJSONObject: payload), now: now)
    }

    @Test func requiresExactOriginAsFirstArgument() {
        let origin = "chrome-extension://npgkbkakmekgkmcephclegfddnppdkdd/"
        #expect(NativeHost.accepts(["host", origin]))
        for args in [[], ["host"], ["host", ""], ["host", origin + "extra"],
                     ["host", "chrome-extension://wrong/", origin], ["host", String(origin.dropLast())]] {
            #expect(!NativeHost.accepts(args))
        }
    }

    @Test func mapsMeasuredBytesAndCurrentETAIntoFrozenWire() throws {
        let job = try activity()
        #expect(job.source == "chrome.downloads" && job.id == id && job.seq == 7)
        #expect(job.title == "Download" && job.state == .running && job.action == nil)
        #expect(job.startedAt == now.addingTimeInterval(-10) && job.updatedAt == now)
        #expect(job.progress == 0.64 && job.eta == now.addingTimeInterval(10))
        let frame = try JSONEncoder().encode(job)
        #expect(try Wire.decodeActivity(frame, source: "chrome.downloads") == job)
        let keys = Set(try Wire.checkFrame(frame).keys)
        #expect(keys == ["v", "type", "source", "id", "seq", "title", "state", "startedAt",
                         "updatedAt", "progress", "eta", "action", "download"])
        #expect(job.download == DownloadInfo(isLarge: false, total: 500, received: 320))
    }

    @Test func sizeThresholdUsesTotalOrMeasuredBytes() throws {
        let exact = try activity(["totalBytes": 50_000_000, "bytesReceived": 50_000_000])
        let known = try activity(["totalBytes": 50_000_001])
        let unknown = try activity(["totalBytes": -1, "bytesReceived": 50_000_001])
        #expect(exact.download?.isLarge == false)
        #expect(exact.download?.total == 50_000_000 && unknown.download?.total == nil && unknown.download?.received == 50_000_001)
        #expect(known.download?.isLarge == true)
        #expect(unknown.download?.isLarge == true && unknown.progress == nil && unknown.eta == nil)
    }

    @Test func fileNameDoesNotReplaceTransferStatus() throws {
        let name = "Résumé 👩🏽‍💻.pdf"
        let paused = try activity(["fileName": "  " + name + " ", "paused": true])
        let waiting = try activity(["fileName": name, "state": "interrupted", "canResume": true])
        #expect(paused.download == DownloadInfo(isLarge: false, paused: true, total: 500, received: 320))
        #expect(waiting.download == DownloadInfo(isLarge: false, interrupted: true, total: 500, received: 320))
        for job in [paused, waiting] {
            #expect(job.title == name && job.state == .running && job.eta == nil)
            let data = try JSONEncoder().encode(job)
            #expect(try Wire.decodeActivity(data, source: job.source) == job)
        }
        let limit = String(repeating: "z", count: 60)
        #expect(try activity(["fileName": limit]).title == limit)
    }

    @Test func unsafeNamesFallBackToGenericTitle() throws {
        let invalid: [Any] = [
            "", " ", ".", "..", "...", "a/b", "a\\b", "https://example.invalid",
            "data:text", "a\nb", "a\tb", "a\u{85}b", "a\u{2028}b", "a\u{2029}b",
            "a\u{061c}b", "a\u{202E}b", "a\u{2066}b", "a\u{200F}b",
            String(repeating: "x", count: 61), "x" + String(repeating: "\u{301}", count: 128),
            NSNull(), true, ["name": "a"]
        ]
        for value in invalid {
            let job = try activity(["fileName": value])
            #expect(job.title == "Download")
        }
        #expect(try activity(["fileName": "/a", "paused": true]).title == "Download paused")
    }

    @Test func revealDeadlineUsesCompletionEvenOnReconnect() throws {
        let end = now.addingTimeInterval(-9)
        let completed = snapshot.merging(["state": "complete", "endedAt": start + 1_000]) { _, new in new }
        let frame = try JSONSerialization.data(withJSONObject: completed)
        let deadline = end.addingTimeInterval(900)
        let recent = try Download.activity(frame, now: deadline.addingTimeInterval(-0.001))
        let expired = try Download.activity(frame, now: deadline)
        #expect(recent.download?.endedAt == end && recent.action?.kind == "revealInFinder")
        #expect(expired.download?.endedAt == end && expired.action == nil && expired.state == .succeeded)
        var legacy = completed
        legacy.removeValue(forKey: "endedAt")
        let oldFrame = try JSONSerialization.data(withJSONObject: legacy)
        #expect(try Download.activity(oldFrame, now: now.addingTimeInterval(900)).action == nil)
    }

    @Test func unknownTotalsAndExpiredTimesDoNotInventEstimates() throws {
        for total in [-1, 0] {
            let job = try activity(["totalBytes": total])
            #expect(job.progress == nil && job.eta == nil && job.state == .running)
        }
        for eta: Any in [NSNull(), start + 5_000, start + 10_000] {
            #expect(try activity(["eta": eta]).eta == nil)
        }
        let delayed = try Download.activity(JSONSerialization.data(withJSONObject: snapshot),
                                            now: now.addingTimeInterval(30))
        #expect(delayed.eta == nil)
        #expect(try activity(["bytesReceived": 0]).progress == 0)
        for bytes in [500, 510] {
            let job = try activity(["bytesReceived": bytes])
            #expect(job.progress == 1 && job.state == .running && job.action == nil)
        }
    }

    @Test func pausedAndResumableAreLiveWithoutCountdown() throws {
        #expect(try activity(["canResume": true]).eta == nil)
        let paused = try activity(["paused": true])
        let resumable = try activity(["state": "interrupted", "canResume": true])
        let suspended = try activity(["state": "interrupted", "paused": true])
        #expect(paused.title == "Download paused" && suspended.title == paused.title)
        #expect(resumable.title == "Download interrupted")
        for job in [paused, resumable, suspended] {
            #expect(job.state == .running && job.progress == 0.64 && job.eta == nil && job.action == nil)
        }
    }

    @Test func terminalStatesAndRevealRequireBrowserConfirmation() throws {
        let failed = try activity(["state": "interrupted"])
        let cancelled = try activity(["state": "interrupted", "cancelled": true, "canResume": true])
        let deleted = try activity(["state": "complete", "exists": false])
        #expect(failed.state == .failed && cancelled.state == .cancelled && deleted.state == .succeeded)
        for job in [failed, cancelled, deleted] {
            #expect(job.action == nil && job.eta == nil)
        }
        let done = try activity(["state": "complete", "totalBytes": -1])
        #expect(done.state == .succeeded && done.progress == 1 && done.eta == nil)
        #expect(done.action?.kind == "revealInFinder")
    }

    @Test func rejectsPrivateFieldsMissingValuesAndInvalidTypes() throws {
        let bad: [[String: Any]] = [
            ["url": "https://example.invalid/"], ["filename": "/tmp/file"], ["downloadId": 3],
            ["source": "cli"], ["title": "unsafe"], ["v": 2], ["type": "activity"], ["state": "unknown"],
            ["id": id.uppercased()], ["seq": 0], ["seq": 9_007_199_254_740_992], ["seq": true],
            ["bytesReceived": -1], ["totalBytes": -2], ["totalBytes": 9_007_199_254_740_992],
            ["totalBytes": 1e300], ["totalBytes": 10.5], ["bytesReceived": 1e300], ["startedAt": -1], ["eta": "12"],
            ["updatedAt": 253_402_300_800_000], ["eta": 2.5], ["paused": 1], ["exists": "yes"],
            ["cancelled": true, "state": "complete"], ["endedAt": start],
            ["state": "interrupted", "canResume": true, "endedAt": start],
            ["state": "complete", "endedAt": false], ["state": "complete", "endedAt": start - 1],
            ["state": "complete", "endedAt": start + 10_001]
        ]
        for fields in bad {
            #expect(throws: WireError.invalidFrame) { try activity(fields) }
        }
        for key in snapshot.keys {
            var incomplete = snapshot
            incomplete.removeValue(forKey: key)
            let data = try JSONSerialization.data(withJSONObject: incomplete)
            #expect(throws: WireError.invalidFrame) { try Download.activity(data) }
        }
        let duplicate = Data(#"{"v":1,"type":"download","v":1}"#.utf8)
        #expect(throws: WireError.invalidFrame) { try Download.activity(duplicate) }
    }

    @Test func nativeFramingHandlesSplitAndCoalescedMessages() throws {
        let encoded = try NativeFrames.encode(snapshot)
        let length = encoded.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        #expect(Int(length) == encoded.count - 4)
        let bytes = Array(encoded + encoded)
        var parser = NativeFrames()
        var received = [Activity]()
        func receive(_ data: Data) throws { received.append(try Download.activity(data, now: now)) }
        for i in 0..<6 {
            try parser.feed(bytes[i...i], deliver: receive)
            #expect(parser.incomplete && received.isEmpty)
        }
        try parser.feed(bytes.dropFirst(6), deliver: receive)
        let expected = try activity()
        #expect(!parser.incomplete && received == [expected, expected])
    }

    @Test func nativeFramingRejectsInvalidLengthsBeforeReadingPayload() throws {
        for length in [UInt32(0), UInt32(Wire.maxFrameBytes + 1), UInt32.max] {
            var parser = NativeFrames()
            let bytes = withUnsafeBytes(of: length) { Array($0) }
            #expect(throws: WireError.invalidFrame) {
                try parser.feed(bytes[...]) { _ in Issue.record("Unexpected payload") }
            }
        }
    }
}
