import AppKit
import Testing
@testable import Arrive

@MainActor
struct ClockQuitTests {
    // Never send the descriptors. A test must not initiate a real session change.
    private func event(_ reason: NSAppleEventDescriptor?, id: AEEventID = kAEQuitApplication)
        -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: id,
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        if let reason { event.setParam(reason, forKeyword: AEKeyword(kAEQuitReason)) }
        return event
    }

    @Test func sessionEndNeverAsksAboutPendingAlarms() {
        var prompts = 0
        for code in [kAEReallyLogOut, kAELogOut, kAERestart, kAEShutDown] {
            for descriptor in [NSAppleEventDescriptor(enumCode: code), .init(typeCode: code)] {
                let reply = ArriveDelegate.terminationReply(for: event(descriptor), warning: "Pending") { _ in
                    prompts += 1
                    return false
                }
                #expect(reply == .terminateNow)
            }
        }
        #expect(prompts == 0)
    }

    @Test func anUpdateQuitsWithoutAskingButThePersonIsAsked() {
        var prompts = 0
        func reply(_ current: NSAppleEventDescriptor?) -> NSApplication.TerminateReply {
            ArriveDelegate.terminationReply(for: current, warning: "Pending", updating: true) { _ in
                prompts += 1
                return false
            }
        }
        #expect(reply(event(nil)) == .terminateNow && prompts == 0)
        #expect(reply(nil) == .terminateCancel && prompts == 1, "⌘Q while Arrive downloads")
        #expect(reply(event(nil, id: kAEOpenDocuments)) == .terminateCancel && prompts == 2)
    }

    @Test func ordinaryQuitHonorsBothChoicesAndOnlyAsksOnce() {
        let events: [NSAppleEventDescriptor?] = [
            nil, event(nil), event(.init(enumCode: kAEQuitAll)), event(.init(string: "unknown")),
            event(.init(enumCode: kAERestart), id: kAEOpenDocuments)
        ]
        for current in events {
            for choice in [true, false] {
                var shown = [String]()
                let reply = ArriveDelegate.terminationReply(for: current, warning: "Pending") { message in
                    shown.append(message)
                    return choice
                }
                #expect(reply == (choice ? .terminateNow : .terminateCancel))
                #expect(shown == ["Pending"])
            }
        }
        let empty = ArriveDelegate.terminationReply(for: nil, warning: nil) { _ in
            Issue.record("Unexpected quit dialog")
            return false
        }
        #expect(empty == .terminateNow)
    }

    @Test func warningNamesSoonestClockAndCountsTheOthers() throws {
        let suite = "ArriveClockQuit-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults)
        defer { model.stop(); defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = ClockEngine(paths: nil, now: { now }, automatic: false)
        try model.installClocks(engine, play: {})
        #expect(model.quitWarning == nil)
        let alarm = try engine.alarm(hour: 19, minute: 0)
        #expect(model.quitWarning == "Your alarm for \(ClockText.time(alarm.end)) won't ring while it's closed.")
        let next = try engine.timer(seconds: 1)
        let prefix = "Your timer for \(ClockText.time(next.end))"
        #expect(model.quitWarning == prefix + " and 1 other won't ring while it's closed.")
        try engine.timer(seconds: 120)
        #expect(model.quitWarning == prefix + " and 2 others won't ring while it's closed.")
        try engine.cancel(id: next.id)
        #expect(model.quitWarning?.contains(" and 1 other ") == true)
    }
}
