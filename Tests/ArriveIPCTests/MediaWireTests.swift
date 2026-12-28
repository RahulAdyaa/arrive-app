import Foundation
import Testing
@testable import ArriveIPC

struct MediaWireTests {
    let id = String(repeating: "a", count: 32)

    private func snapshot(_ title: String = "L.A.N.T.E.R.N.", artist: String = "ta.lo.mi") -> MediaFrame {
        .snapshot(MediaSnapshot(id: id, seq: 1, site: .youtubeMusic, state: .playing,
                                ageMs: 3000, title: title, artist: artist, controls: [.pause]))
    }

    @Test func strictDirectionsAndTypedRoundTrip() throws {
        let frames: [MediaFrame] = [
            snapshot(), .clear(id: id, seq: 2),
            .snapshot(MediaSnapshot(id: id, seq: 3, site: .youtube, state: .paused, ageMs: 0, controls: [])),
            .command(MediaCommand(id: id, seq: 1, request: 3, action: .pause)),
            .result(MediaCommandResult(id: id, seq: 1, request: 3, status: .ok))
        ]
        for frame in frames {
            let command: Bool
            if case .command = frame { command = true } else { command = false }
            let encoded = try MediaWire.encode(frame)
            #expect(try MediaWire.decode(encoded, direction: command ? .toWorker : .toApp) == frame)
            #expect(throws: (any Error).self) {
                try MediaWire.decode(encoded, direction: command ? .toApp : .toWorker)
            }
        }
    }

    @Test func sanitizeOneLabelWithoutDroppingPlayerOrDottedNames() throws {
        let values = ["https://example.invalid/private", " WWW.private.test", "\u{202E}bad", "x\ny",
                      "x\u{0085}y", String(repeating: "x", count: 161), String(repeating: "🚀", count: 129)]
        for value in values {
            let data = try MediaWire.encode(snapshot(value))
            guard case .snapshot(let frame) = try MediaWire.decode(data, direction: .toApp) else {
                Issue.record("Missing snapshot")
                continue
            }
            #expect(frame.title == nil)
            #expect(frame.artist == "ta.lo.mi")
            #expect(!String(decoding: data, as: UTF8.self).contains("private"))
        }
        #expect(MediaWire.label("e\u{301}")?.unicodeScalars.count == 1)
        #expect(MediaWire.label("L.A.N.T.E.R.N.") == "L.A.N.T.E.R.N.")
        #expect(MediaWire.label("ta.lo.mi") == "ta.lo.mi")
    }

    @Test func malformedOrSmuggledFieldsNeverCrossMedia() throws {
        let valid = #"{"v":1,"source":"chrome.media","type":"snapshot","id":"\#(id)","seq":1,"site":"youtube","state":"playing","ageMs":1200,"controls":["pause"]}"#
        _ = try MediaWire.decode(Data(valid.utf8), direction: .toApp)
        let mutations = [
            (#""v":1"#, #""v":1,"\u0076":1"#), (#""v":1"#, #""v":true"#),
            (#""seq":1"#, #""seq":1.0"#), (#""seq":1"#, #""seq":2147483648"#),
            (#""seq":1"#, #""seq":0"#), ("1200", "1e3"), ("1200", "-1"), ("1200", "86400001"),
            ("youtube", "spotify"), ("chrome.media", "chrome.downloads"), ("playing", "lost"),
            (id, id.uppercased()), (id, "a"), (#"["pause"]"#, #"["pause","pause"]"#),
            (#"["pause"]"#, #"["play"]"#), (#"["pause"]"#, #"["next"]"#),
            ("}", #","artwork":"seed"}"#), ("}", #","url":"seed"}"#), ("}", #","title":null}"#),
            ("}", #","artist":{"name":"seed"}}"#), ("}", ",}")
        ]
        for (needle, replacement) in mutations {
            let raw = valid.replacingOccurrences(of: needle, with: replacement)
            #expect(throws: (any Error).self) {
                try MediaWire.decode(Data(raw.utf8), direction: .toApp)
            }
        }
        for bytes in [Data(), Data([0xff]), Data(valid.utf8) + Data(repeating: 32, count: 4096)] {
            #expect(throws: (any Error).self) { try MediaWire.decode(bytes, direction: .toApp) }
        }
    }
}
