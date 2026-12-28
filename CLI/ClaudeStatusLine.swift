import ArriveIPC
import Darwin
import Foundation

enum ClaudeStatusLine {
    static func run(forward: Bool) {
        // Scripts that render a constant string can exit without reading.
        // Drain stdin even then, and never pass JSON to a shell as code.
        signal(SIGPIPE, SIG_IGN)
        var passing = forward
        let limit = 1_048_576
        var sample: Data? = Data()
        do {
            while let data = try FileHandle.standardInput.read(upToCount: 16_384), !data.isEmpty {
                if passing {
                    do { try FileHandle.standardOutput.write(contentsOf: data) }
                    catch { passing = false }
                }
                if let count = sample?.count, count + data.count > limit { sample = nil }
                sample?.append(data)
            }
        } catch { return }
        // The user's command can't finish until its input ends.
        try? FileHandle.standardOutput.close()
        if let sample, !sample.isEmpty { ClaudeUsage.submit(sample) }
    }
}
