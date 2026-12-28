import Foundation
import Testing
import HubCore

struct WireTests {
    private let source = "chrome.downloads"
    private let example = #"{"v":1,"type":"activity","source":"chrome.downloads","id":"9d063a05-368d-4159-9b97-22d213d028ad","seq":5,"title":"Download","state":"running","progress":0.64,"eta":"2026-12-20T09:01:00Z","startedAt":"2026-12-20T09:00:00Z","updatedAt":"2026-12-20T09:00:40Z","action":null}"#

    private func decode(replacing field: String, with value: String) throws -> Activity {
        let replacement = example.replacingOccurrences(of: field, with: value)
        return try Wire.decodeActivity(Data(replacement.utf8), source: source)
    }

    @Test func exampleRoundTrip() throws {
        let decoded = try Wire.decodeActivity(Data(example.utf8), source: source)
        #expect(decoded.seq == 5)
        #expect(decoded.progress == 0.64)
        #expect(decoded.eta?.timeIntervalSince(decoded.updatedAt) == 20)
        #expect(decoded.updatedAt.timeIntervalSince(decoded.startedAt) == 40)
        let data = try JSONEncoder().encode(decoded)
        #expect(try Wire.decodeActivity(data, source: source) == decoded)
        #expect(throws: WireError.invalidActivity) {
            try Wire.decodeActivity(data, source: "other")
        }
    }

    @Test func requiredEvenWhenNull() throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000.001)
        let activity = Activity(source: source, id: UUID().uuidString.lowercased(), seq: 1,
                                title: "Silent build", state: .succeeded, startedAt: now, updatedAt: now)
        let data = try JSONEncoder().encode(activity)
        let object = try Wire.checkFrame(data)
        #expect(try Wire.decodeActivity(data, source: source) == activity)
        for key in ["eta", "action", "progress"] {
            #expect(object[key] is NSNull)
        }
        for key in object.keys {
            var missing = object
            missing.removeValue(forKey: key)
            let invalid = try JSONSerialization.data(withJSONObject: missing)
            #expect(throws: WireError.self) { try Wire.decodeActivity(invalid, source: source) }
        }
    }

    @Test func millisecondPrecisionAcrossProcesses() throws {
        let id = UUID().uuidString.lowercased()
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        for offset in [0, 1, 2, 3, 8, 119, 222, 333, 444, 999] {
            let start = base.addingTimeInterval(Double(offset) / 1_000)
            let activity = Activity(source: source, id: id, seq: 1, title: "Build", state: .running,
                                    startedAt: start, updatedAt: start)
            let frame = try JSONEncoder().encode(activity)
            #expect(try Wire.decodeActivity(frame, source: source) == activity)
        }
    }

    @Test func validation() throws {
        let bad: [(String, String)] = [
            (#""seq":5"#, #""seq":0"#), (#""seq":5"#, #""seq":-2"#),
            (#""seq":5"#, #""seq":9007199254740992"#), (#""seq":5"#, #""seq":5.0"#),
            (#""seq":5"#, #""seq":true"#), (#""seq":5"#, #""seq":"5""#),
            ("9d063a05", "9D063A05"), ("9d063a05-", "9d063a05"),
            ("running", "succeeded"), ("running", "lost"), ("running", "paused"),
            ("0.64", "-0.01"), ("0.64", "1.1"), ("0.64", "false"), ("0.64", #""1""#),
            ("Download", "  "), ("Download", #"Run\nAgain"#), ("Download", #"\u2028"#),
            ("Download", String(repeating: "🛠", count: 129)),
            ("09:01:00Z", "09:01:00.3Z"), ("09:01:00Z", "09:01:00.3333Z"),
            ("09:01:00Z", "09:01:00+00:00"), ("09:01:00Z", "09:01:00z"),
            ("09:01:00Z", "29:12:00Z"), ("12-20T", "02-31T"), ("12-20T", "12-20 "),
            ("activity", "hello"), ("null", #"{"kind":"focusApp","exec":"rm"}"#),
            ("null", "{}"), ("null", #"{"kind":true}"#)
        ]
        for (old, replacement) in bad {
            #expect(throws: WireError.self) { try decode(replacing: old, with: replacement) }
        }
    }

    @Test func boundsAndTimestamps() throws {
        for value in ["0", "1", "1e-3"] {
            let activity = try decode(replacing: "0.64", with: value)
            #expect(activity.progress == Double(value))
        }
        for fraction in [".001", ".012", ".900", ".999"] {
            let activity = try decode(replacing: "09:01:00Z", with: "09:01:00" + fraction + "Z")
            let data = try JSONEncoder().encode(activity)
            #expect(try Wire.decodeActivity(data, source: source) == activity)
            #expect(try Wire.checkFrame(data)["eta"] as? String == "2026-12-20T09:01:00" + fraction + "Z")
        }
        let longTitle = String(repeating: "🛠", count: 128)
        #expect(try decode(replacing: "Download", with: longTitle).title == longTitle)
        #expect(try decode(replacing: #""seq":5"#, with: #""seq":9007199254740991"#).seq == 9_007_199_254_740_991)
    }

    @Test func sourceNames() {
        for name in ["a", "cli.0_one-test", String(repeating: "x", count: 64)] {
            #expect(Wire.validSource(name))
        }
        for name in ["", "0cli", ".cli", "Hey", "é", "cli/", "a\n", String(repeating: "x", count: 65)] {
            #expect(!Wire.validSource(name))
        }
    }

    @Test func compatibility() throws {
        for kind in ["focusApp", "revealInFinder"] {
            let result = try decode(replacing: "null", with: #"{"kind":"\#(kind)"}"#)
            #expect(result.action?.kind == kind)
        }
        #expect(try decode(replacing: "null", with: #"{"kind":"future"}"#).action == nil)
        let extra = #"null,"extra":[{"v":1},{"v":2}],"other":"one\"two:[]{}""#
        #expect(try decode(replacing: "null", with: extra).title == "Download")
    }

    @Test func aRunOnGitHubTravelsAsNameAndNumber() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000), run = ActionsRun(repository: "made-up/pro.ject", id: 77)
        func job(_ source: String) -> Activity {
            Activity(source: source, id: "9d063a05-368d-4159-9b97-22d213d028ad", seq: 1, title: "Tests", state: .running,
                     startedAt: now, updatedAt: now, run: run)
        }
        let data = try JSONEncoder().encode(job(ActionsRun.source))
        #expect(try Wire.decodeActivity(data, source: ActionsRun.source).run == run)
        #expect(run?.page.absoluteString == "https://github.com/made-up/pro.ject/actions/runs/77")
        #expect(job("cli").run == nil)
        for (name, id) in [("a", 1), ("a/b/c", 1), ("a/..", 1), ("a/b?x", 1), ("a b/c", 1), ("é/c", 1), ("/c", 1), ("a/b", 0)] {
            #expect(ActionsRun(repository: name, id: Int64(id)) == nil)
        }
        // An unknown form costs the link, never the job.
        let odd = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "77", with: "\"x\"")
        let read = try Wire.decodeActivity(Data(odd.utf8), source: ActionsRun.source)
        #expect(read.run == nil && read.title == "Tests")
    }

    @Test func framing() throws {
        let valid = #"{"v":1,"type":"hello"}"#
        let padded = Data(valid.utf8) + Data(repeating: 32, count: Wire.maxFrameBytes - valid.utf8.count)
        #expect(try Wire.checkFrame(padded)["type"] as? String == "hello")
        var bad = [
            "", "[]", "{}", #"{"v":2,"type":"hello"}"#, #"{"v":1.0,"type":"hello"}"#,
            #"{"v":true,"type":"hello"}"#, #"{"v":"1","type":"hello"}"#,
            #"{"v":1,"type":""}"#, #"{"v":1,"v":1,"type":"hello"}"#,
            #"{"v":1,"\u0076" :1,"type":"hello"}"#,
            #"{"v":1,"type":"hello","a":[{"k":1,"k":2}]}"#,
            #"{"v":1,"type":"hello","a":[1,]}"#, #"{"v":1,"type":"hello",}"#,
            #"{"v":1,"type":"hello","field":"bad\"}"#,
            valid + "\r", valid + "\n", valid + valid
        ].map { Data($0.utf8) }
        bad += [padded + Data([32]), Data([0xff]), Data(valid.utf16.flatMap { [UInt8($0), 0] })]
        let deep = String(valid.dropLast()) + #","nested":"# + String(repeating: "[", count: 1_024)
            + String(repeating: "]", count: 1_024) + "}"
        bad.append(Data(deep.utf8))
        for frame in bad {
            #expect(throws: WireError.invalidFrame) { try Wire.checkFrame(frame) }
        }
    }
}
