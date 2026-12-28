import Testing
@testable import Arrive

// Advance the clock only between completed reads on the serial worker.
private final class RateDevice {
    var now = ContinuousClock.now
    var rate = 48_000.0
    var fixedStartRate: Double?
    var refused = false
    var status: Int32 = 1
    var probes = 0
    var events: [String] = []

    func time() -> ContinuousClock.Instant { now }

    func open(_ group: SoundGroup) -> SoundTap? {
        events.append("open")
        guard !refused else { return nil }
        return SoundTap(rate: fixedStartRate ?? rate, sampleRate: {
            self.probes += 1
            return self.rate
        }, read: { levels, windows in
            if self.status > 0 {
                windows = 3
                levels[0] = 1
            }
            return self.status
        }, close: { self.events.append("close") })
    }
}

@MainActor struct SoundRateTests {
    private func group(route: UInt64 = 1) -> SoundGroup {
        let app = SoundApp(key: "test", name: "", path: "", pid: 32)
        return SoundGroup(app: app, clients: [SoundClient(app: app, object: 7, pid: 32, route: route)])
    }

    @Test func checksOncePerSecondAndRestartsOncePerChange() async throws {
        let device = RateDevice()
        let input = SoundCapture(now: device.time, open: device.open)
        input.replace([group()])
        _ = await input.readings()
        device.rate = 16_000
        device.now += .milliseconds(999)
        _ = await input.readings()
        #expect(device.probes == 0)
        device.now += .milliseconds(1)
        let transition = try #require(await input.readings().first)
        #expect(transition.windows == 1 && transition.levels == nil)
        #expect(device.events == ["open", "close", "open"])
        let fresh = try #require(await input.readings().first)
        #expect(fresh.windows == 3 && fresh.levels?.first == 1)
        #expect(device.probes == 1)

        for rate in [16_000, 0, 16_000, 48_000, 48_000] {
            device.rate = Double(rate)
            device.now += .seconds(1)
            _ = await input.readings()
        }
        #expect(device.probes == 6)
        input.close()
        _ = await input.readings()
        #expect(device.events == ["open", "close", "open", "close", "open", "close"])
    }

    @Test func refusedOrStaleReplacementStaysClosedUntilRouteChange() async {
        for refused in [true, false] {
            let device = RateDevice()
            let input = SoundCapture(now: device.time, open: device.open)
            input.replace([group()])
            _ = await input.readings()
            device.refused = refused
            device.fixedStartRate = 48_000
            device.rate = 16_000
            device.now += .seconds(1)
            _ = await input.readings()
            device.refused = false
            device.fixedStartRate = nil
            for _ in 0..<3 {
                device.now += .seconds(1)
                input.replace([group()])
                #expect(await input.readings().isEmpty)
            }
            #expect(device.events == (refused ? ["open", "close", "open"] : ["open", "close", "open", "close"]))
            input.replace([group(route: 2)])
            #expect(await input.readings().count == 1)
            input.close()
        }
    }

    @Test func failedStartOrNoBuffersNeverTriggersARateRestart() async {
        for refused in [true, false] {
            let device = RateDevice()
            device.refused = refused
            device.status = 0
            let input = SoundCapture(now: device.time, open: device.open)
            input.replace([group()])
            _ = await input.readings()
            device.rate = 16_000
            device.refused = false
            for _ in 0..<4 {
                device.now += .seconds(1)
                _ = await input.readings()
            }
            #expect(device.probes == 0)
            #expect(device.events == (refused ? ["open"] : ["open", "close"]))
            #expect(await input.readings().isEmpty)
        }
    }
}
