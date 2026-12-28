import AppKit
import Testing
@testable import Arrive

/// Exercise the actual event descriptors in memory, without sending any Apple Events.
struct PlayerEventsTests {
    private typealias Descriptor = NSAppleEventDescriptor

    private func reply(_ value: Descriptor? = nil, error: Int32? = nil) -> Descriptor {
        let result = Descriptor(eventClass: kCoreEventClass, eventID: kAEAnswer, targetDescriptor: nil,
                                returnID: AEReturnID(kAutoGenerateReturnID),
                                transactionID: AETransactionID(kAnyTransactionID))
        if let value { result.setParam(value, forKeyword: keyDirectObject) }
        if let error { result.setParam(.init(int32: error), forKeyword: keyErrorNumber) }
        return result
    }

    private func code(_ value: OSType) -> String {
        withUnsafeBytes(of: value.bigEndian) { String(decoding: $0, as: UTF8.self) }
    }

    @Test func refusesToAskForPermissionForAnUnrelatedPID() async {
        await #expect(throws: PlayerEvents.Failure.unavailable) {
            try await Task.detached {
                try PlayerEvents.authorize(.appleMusic, pid: getpid())
            }.value
        }
    }

    @Test func queriesOnlyStateTitleAndArtistUnderOneDeadline() throws {
        var elapsed: TimeInterval = 0
        var properties: [String] = []
        var budgets: [TimeInterval] = []
        let track = try PlayerEvents.perform(nil, to: .spotify, pid: getpid(), running: { true },
                                             uptime: { elapsed }) { event, remaining in
            budgets.append(remaining)
            elapsed += 0.5
            #expect(event.eventClass == kAECoreSuite && event.eventID == kAEGetData)
            let property = try #require(event.paramDescriptor(forKeyword: keyDirectObject))
            let key = try #require(property.forKeyword(AEKeyword(keyAEKeyData)))
            properties.append(code(key.typeCodeValue))
            if properties.count == 1 { return reply(.init(enumCode: 0x6b505350)) } // kPSP
            let parent = try #require(property.forKeyword(AEKeyword(keyAEContainer)))
            let parentKey = try #require(parent.forKeyword(AEKeyword(keyAEKeyData)))
            #expect(code(parentKey.typeCodeValue) == "pTrk")
            return properties.count == 2 ? reply(.init(string: "Title")) : reply(error: Int32(errAENoSuchObject))
        }
        #expect(properties == ["pPlS", "pnam", "pArt"])
        #expect(budgets == [2, 1.5, 1])
        #expect(track == MusicTrack(source: .spotify, title: "Title", artist: "", isPlaying: true, canControl: true))
    }

    @Test func commandsTargetOnlyTheExistingProcess() throws {
        let commands: [(MusicCommand, String)] = [(.playPause, "PlPs"), (.next, "Next"), (.previous, "Prev")]
        for source in [MusicSource.appleMusic, .spotify] {
            for (command, id) in commands {
                var sent = 0
                _ = try PlayerEvents.perform(command, to: source, pid: getpid(), running: { true }) { event, _ in
                    sent += 1
                    let target = try #require(event.attributeDescriptor(forKeyword: keyAddressAttr))
                    #expect(target.descriptorType == typeKernelProcessID)
                    #expect(target.data == Descriptor(processIdentifier: getpid()).data)
                    #expect(code(event.eventClass) == (source == .spotify ? "spfy" : "hook"))
                    #expect(code(event.eventID) == id)
                    return reply()
                }
                #expect(sent == 1)
            }
        }
    }

    @Test func abortsBetweenEventsIfPlayerExitsOrDeadlinePasses() {
        for exits in [true, false] {
            var sent = 0
            let expected: PlayerEvents.Failure = exits ? .unavailable : .timeout
            #expect(throws: expected) {
                try PlayerEvents.perform(nil, to: .appleMusic, pid: getpid(), running: { !exits || sent == 0 },
                                         uptime: { sent == 0 ? 0 : 2 }) { _, _ in
                    sent += 1
                    return reply(.init(enumCode: 0x6b505370)) // kPSp
                }
            }
            #expect(sent == 1)
        }
    }

    @Test func distinguishesDeniedFromTimeoutAndStopped() throws {
        #expect(throws: PlayerEvents.Failure.denied) {
            try PlayerEvents.perform(nil, to: .spotify, pid: getpid(), running: { true }) { _, _ in
                reply(error: Int32(errAEEventNotPermitted))
            }
        }
        #expect(throws: PlayerEvents.Failure.timeout) {
            try PlayerEvents.perform(nil, to: .spotify, pid: getpid(), running: { true }) { _, _ in
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(errAETimeout))
            }
        }
        let stopped = try PlayerEvents.perform(nil, to: .spotify, pid: getpid(), running: { true }) { _, _ in
            reply(.init(enumCode: 0x6b505353)) // kPSS
        }
        #expect(stopped == nil)
    }
}
