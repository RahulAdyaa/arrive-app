import Foundation
import HubCore
import Testing

struct DownloadInfoTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func snapshot(_ info: DownloadInfo?, source: String = DownloadInfo.source,
                          state: ActivityState = .succeeded) -> Activity {
        Activity(source: source, id: UUID().uuidString.lowercased(), seq: 1,
                 title: "Download", state: state, startedAt: start,
                 updatedAt: start.addingTimeInterval(15), download: info)
    }

    @Test func optionalMetadataIsScopedToChrome() throws {
        for job in [snapshot(nil), snapshot(DownloadInfo(isLarge: true), source: "cli")] {
            let frame = try JSONEncoder().encode(job)
            #expect(job.download == nil)
            #expect(try Wire.checkFrame(frame)["download"] == nil)
            #expect(try Wire.decodeActivity(frame, source: job.source) == job)
        }
        let cli = snapshot(nil, source: "cli")
        var frame = try Wire.checkFrame(JSONEncoder().encode(cli))
        frame["download"] = "other producer data"
        let data = try JSONSerialization.data(withJSONObject: frame)
        #expect(try Wire.decodeActivity(data, source: cli.source) == cli)
    }

    @Test func roundTripsFlagsAndPreciseCompletionTime() throws {
        let live = snapshot(DownloadInfo(isLarge: false, paused: true, interrupted: true), state: .running)
        let done = snapshot(DownloadInfo(isLarge: true, endedAt: start.addingTimeInterval(1.234)))
        for job in [live, done] {
            let data = try JSONEncoder().encode(job)
            let info = try #require(Wire.checkFrame(data)["download"] as? [String: Any])
            if job.state == .running {
                #expect(info["endedAt"] == nil)
            } else {
                #expect(info["endedAt"] as? String == "2027-01-15T08:00:01.234Z")
            }
            #expect(try Wire.decodeActivity(data, source: job.source) == job)
        }
    }

    @Test func theSizeIsOptionalAndPositive() throws {
        let job = snapshot(DownloadInfo(isLarge: false, total: 1000), state: .running)
        let data = try JSONEncoder().encode(job)
        #expect((try Wire.checkFrame(data)["download"] as? [String: Any])?["total"] as? Int == 1000)
        #expect(try Wire.decodeActivity(data, source: job.source) == job)
        let old = try JSONEncoder().encode(snapshot(DownloadInfo(isLarge: false), state: .running))
        #expect((try Wire.checkFrame(old)["download"] as? [String: Any])?["total"] == nil)
        #expect(try Wire.decodeActivity(old, source: job.source).download?.total == nil)
    }

    @Test func whatHasArrivedSoFarIsOptionalToo() throws {
        let job = snapshot(DownloadInfo(isLarge: false, total: 1000, received: 0), state: .running)
        let data = try JSONEncoder().encode(job)
        #expect((try Wire.checkFrame(data)["download"] as? [String: Any])?["received"] as? Int == 0)
        #expect(try Wire.decodeActivity(data, source: job.source) == job)
        let old = try JSONEncoder().encode(snapshot(DownloadInfo(isLarge: false, total: 1000), state: .running))
        #expect((try Wire.checkFrame(old)["download"] as? [String: Any])?["received"] == nil)
        #expect(try Wire.decodeActivity(old, source: job.source).download?.received == nil)
    }

    @Test func rejectsInvalidDownloadFieldsAndTimes() throws {
        let job = snapshot(DownloadInfo(isLarge: true, endedAt: start))
        var frame = try Wire.checkFrame(JSONEncoder().encode(job))
        let info = try #require(frame["download"] as? [String: Any])
        let invalid: [[String: Any]] = [
            ["isLarge": 1], ["total": 0], ["total": -5], ["total": "9"], ["received": -1], ["received": "9"], ["paused": "no"], ["interrupted": NSNull()],
            ["endedAt": 1_800_000_000], ["endedAt": "2027-01-15T08:00:00.5Z"],
            ["endedAt": "2027-01-15T07:59:59Z"], ["endedAt": "2027-01-15T08:00:15.001Z"]
        ]
        for fields in invalid {
            frame["download"] = info.merging(fields) { _, new in new }
            let data = try JSONSerialization.data(withJSONObject: frame)
            #expect(throws: WireError.invalidActivity) { try Wire.decodeActivity(data, source: job.source) }
        }
        let live = snapshot(job.download, state: .running)
        #expect(throws: WireError.invalidActivity) { try JSONEncoder().encode(live) }
    }
}
