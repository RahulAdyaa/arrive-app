import AppKit
import QuartzCore

/// Separate process and main run loop from the animated test. Both processes
/// timestamp against the same host clock, without synchronizing each frame.
@MainActor private final class Probe: NSObject {
    var finished = false
    var samples: [(display: Double, target: Double, callback: Double)] = []

    @objc func tick(_ link: CADisplayLink) {
        samples.append((link.timestamp, link.targetTimestamp, CACurrentMediaTime()))
        if samples.count == 2 {
            FileHandle.standardOutput.write(Data("ready\n".utf8))
        }
    }
}

@main private struct DisplayControl {
    @MainActor static func main() throws {
        guard #available(macOS 14, *), CommandLine.arguments.count == 2 else {
            throw ControlError.needsMacOS14AndOutputPath
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard let screen = NSScreen.screens.first(where: {
            guard let id = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return CGDisplayIsBuiltin(id.uint32Value) != 0 && $0.safeAreaInsets.top > 0
        }), screen.maximumFramesPerSecond > 0 else { throw ControlError.noBuiltInNotch }

        let probe = Probe()
        probe.samples.reserveCapacity(8000)
        let hz = screen.maximumFramesPerSecond
        let rate = Float(hz)
        let link = screen.displayLink(target: probe, selector: #selector(Probe.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.add(to: .main, forMode: .common)
        // Closing the pipe after the test, even on failure, ends the recording.
        DispatchQueue.global(qos: .utility).async {
            _ = readLine()
            DispatchQueue.main.async { probe.finished = true }
        }
        while !probe.finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1)) }
        link.invalidate()

        var csv = "display_s,target_s,callback_s,requested_hz\n"
        for sample in probe.samples {
            csv += "\(sample.display),\(sample.target),\(sample.callback),\(hz)\n"
        }
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        try Data(csv.utf8).write(to: url, options: .withoutOverwriting)
    }

    private enum ControlError: Error {
        case needsMacOS14AndOutputPath, noBuiltInNotch
    }
}
