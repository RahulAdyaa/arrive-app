import Foundation
import SwiftUI
import Testing
@testable import Arrive

/// Made-up releases. No test asks GitHub or installs anything.
@MainActor private final class FakeReleases {
    let suite = "ArriveUpdates-" + UUID().uuidString
    let defaults: UserDefaults
    let folder = URL(fileURLWithPath: "/private/tmp/ArU-" + UUID().uuidString.prefix(8))
    var latest: AppVersion? = AppVersion("0.1.2")
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var asked = 0, news: [AppVersion] = [], notices: [String] = []
    var end: (@MainActor @Sendable (Int32) -> Void)?
    var refuses = false
    /// GitHub answers only when the test says so.
    var slow = false, answer: CheckedContinuation<Void, Never>?
    var online = true, pauses: [TimeInterval] = [], runs = 0

    init() throws { defaults = try #require(UserDefaults(suiteName: suite)) }

    /// Each call is a new launch with the same settings.
    func launch(_ version: String? = "0.1.1") -> (updates: Updates, says: String?) {
        let updates = Updates(defaults: defaults, tools: .init(latest: { [unowned self] in
            asked += 1
            if slow { await withCheckedContinuation { answer = $0 } }
            guard let latest else { throw URLError(.notConnectedToInternet) }
            return latest
        }, install: { [unowned self] _, done in
            if refuses { throw CocoaError(.fileNoSuchFile) }
            runs += 1
            end = done
        }, isOnline: { [unowned self] in online }, pause: { [unowned self] seconds in
            pauses.append(seconds)
            try await Task.sleep(for: .milliseconds(1))
        }), now: { [unowned self] in now })
        updates.onNews = { [unowned self] in news.append($0) }
        updates.onNotice = { [unowned self] in notices.append($0) }
        return (updates, updates.start(version.flatMap { AppVersion($0) }, folder: folder))
    }

    func close() { defaults.removePersistentDomain(forName: suite) }

    /// The script ends with this number, each time that it runs.
    func ends(_ code: Int32, times: Int) async throws {
        for _ in 0..<times {
            try await until { self.end != nil }
            let done = end
            end = nil
            done?(code)
        }
    }

    func until(_ done: () -> Bool) async throws {
        for _ in 0..<2000 where !done() { try await Task.sleep(for: .milliseconds(1)) }
        try #require(done())
    }
}

@MainActor
struct UpdatesTests {
    private func releases(_ body: (FakeReleases) async throws -> Void) async throws {
        let fake = try FakeReleases()
        defer { fake.close() }
        try await body(fake)
    }

    @Test func versionsCompareAsNumbers() throws {
        let old = try #require(AppVersion("0.1.9")), new = try #require(AppVersion("0.1.10"))
        #expect(old < new && new < AppVersion("1.0.0")! && !(new < new) && new.description == "0.1.10")
        for text in ["", "1", "1.2", "1.2.3.4", "1.2.x", "1..3", "-1.2.3", "1.2.3 ", "1.2.3-beta", "1.2.٣", "1.2.9999999"] {
            #expect(AppVersion(text) == nil, "\(text)")
        }
    }

    @Test func onlyTheAddressOfAReleaseHereCounts() {
        let tag = Updates.repository + "/releases/tag/v"
        #expect(AppVersion(release: tag + "0.1.2") == AppVersion("0.1.2"))
        for address in [Updates.repository + "/releases", tag, tag + "0.1.2/../../x", tag + "0.1.2?x",
                        "http://github.com/RahulAdyaa/arrive-app/releases/tag/v9.0.0", "https://example.com/releases/tag/v9.0.0"] {
            #expect(AppVersion(release: address) == nil, "\(address)")
        }
    }

    @Test func onlyAnInstalledCopyUpdatesItself() async throws {
        let home = URL(fileURLWithPath: "/Users/made-up")
        func installed(_ path: String, _ profile: String? = nil) -> Bool {
            Updates.isInstalled(URL(fileURLWithPath: path), home: home, profile: profile)
        }
        #expect(installed("/Users/made-up/Applications/Arrive.app") && installed("/Applications/Arrive.app"))
        #expect(!installed("/Users/made-up/Downloads/Arrive.app") && !installed("/Users/made-up/code/dist/Arrive.app"))
        #expect(!installed("/Applications/Arrive.app", "/private/tmp/profile"))
        #expect(Updates.bundled == nil, "A test isn't installed")
        try await releases { fake in
            let updates = fake.launch(nil).updates
            await updates.check(asked: true)
            updates.install()
            #expect(fake.asked == 0 && updates.current == nil && updates.state == .none && fake.end == nil)
        }
    }

    @Test func aNewVersionIsAnnouncedOnceAndStaysInThePanel() async throws {
        try await releases { fake in
            let new = try #require(AppVersion("0.1.2"))
            var updates = fake.launch().updates
            #expect(await updates.check())
            #expect(updates.state == .ready(new) && fake.news == [new])
            #expect(await updates.check())
            updates = fake.launch().updates
            #expect(updates.state == .ready(new), "Also after opening Arrive again")
            #expect(await updates.check())
            #expect(fake.news == [new] && fake.notices.isEmpty)
            #expect(UpdateLine.text(updates.state) == "Arrive 0.1.2 is ready")
            updates = fake.launch("0.1.2").updates
            #expect(updates.state == .none, "Installed some other way")
        }
    }

    @Test func theSameOrAnOlderVersionIsNoNews() async throws {
        try await releases { fake in
            let updates = fake.launch().updates
            for version in ["0.1.1", "0.1.0"] {
                fake.latest = AppVersion(version)
                await updates.check(asked: true)
                #expect(updates.state == .none && UpdateLine.text(updates.state) == nil)
            }
            #expect(fake.news.isEmpty && fake.notices == Array(repeating: "Arrive is up to date. This is 0.1.1.", count: 2))
        }
    }

    @Test func offlineIsSaidOnlyToWhoAsked() async throws {
        try await releases { fake in
            fake.latest = nil
            let updates = fake.launch().updates
            #expect(await !updates.check())
            #expect(fake.notices.isEmpty && updates.wait == 0)
            #expect(await !updates.check(asked: true))
            #expect(fake.notices.count == 1 && !updates.checking)
        }
    }

    @Test func itAsksOnceADay() async throws {
        try await releases { fake in
            let updates = fake.launch().updates
            #expect(updates.wait == 0)
            await updates.check()
            #expect(updates.wait == Updates.day)
            #expect(fake.launch().updates.wait == Updates.day, "Opening Arrive again doesn't ask again")
            fake.now += Updates.day - 60
            #expect(updates.wait == 60)
            fake.now += 120
            #expect(updates.wait == 0)
            fake.now -= 10 * Updates.day
            #expect(updates.wait == 0, "The Mac's clock was set back")
        }
    }

    @Test func offStaysOff() async throws {
        try await releases { fake in
            let updates = fake.launch().updates
            #expect(updates.isOn)
            updates.toggle()
            #expect(!updates.isOn && !fake.launch().updates.isOn)
            await updates.check(asked: true)
            #expect(fake.asked == 1, "Asking by hand still works")
        }
    }

    @Test func theNewArriveSaysHowItWent() async throws {
        try await releases { fake in
            let updates = fake.launch().updates
            await updates.check()
            updates.install()
            #expect(updates.isInstalling)
            #expect(fake.launch("0.1.2").says == "Arrive is up to date. This is 0.1.2.")
            #expect(fake.launch("0.1.2").says == nil, "Said once")
            updates.install()
            #expect(fake.launch("0.1.2").says == nil, "A second click does nothing")
        }
        try await releases { fake in
            let updates = fake.launch().updates
            await updates.check()
            updates.install()
            let back = fake.launch()
            #expect(back.says == "The update didn’t start, so Arrive 0.1.1 is back.")
            #expect(back.updates.state == .ready(AppVersion("0.1.2")!), "It can be tried again")
        }
    }

    @Test func aScriptThatStopsEarlyCanBeTriedAgain() async throws {
        try await releases { fake in
            let updates = fake.launch().updates, new = try #require(AppVersion("0.1.2"))
            await updates.check()
            updates.install()
            fake.end?(1)
            #expect(updates.state == .failed(new, .other) && fake.launch().says == nil)
            fake.refuses = true
            updates.install()
            #expect(updates.state == .failed(new, .other) && fake.launch().says == nil)
            fake.refuses = false
            updates.install()
            #expect(updates.state == .installing(new))
        }
    }

    /// ARRIVE_UPDATE_SHOTS is a folder for pictures of the texts.
    private func shot(_ updates: Updates, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["ARRIVE_UPDATE_SHOTS"] else { return }
        for dark in [false, true] {
            let host = NSHostingView(rootView: UpdateLine(updates: updates).frame(width: 328).padding(12)
                .background(Color(nsColor: .windowBackgroundColor)))
            let panel = NSPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            panel.setContentSize(host.fittingSize)
            panel.contentView = host
            defer { panel.contentView = nil }
            host.layoutSubtreeIfNeeded()
            let size = host.bounds.size
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("0.1.4-\(name)-\(dark ? "dark" : "light").png"))
        }
    }

    @Test func theNumbersOfTheScriptHaveWords() async throws {
        let said: [(Int32, Updates.Problem)] = [(1, .other), (12, .full), (13, .stuck), (15, .rights), (64, .other), (-1, .other)]
        for (code, problem) in said {
            try await releases { fake in
                let updates = fake.launch().updates, new = try #require(AppVersion("0.1.2"))
                await updates.check()
                updates.install()
                fake.end?(code)
                #expect(updates.state == .failed(new, problem) && fake.pauses.isEmpty)
                #expect(UpdateLine.text(updates.state) == problem.text)
                try shot(updates, "\(problem)")
            }
        }
        let script = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("get.sh"), encoding: .utf8)
        for problem in [Updates.Problem.offline, .gitHub, .full, .stuck, .start, .rights] {
            #expect(script.contains("why=\(problem.rawValue) stop") || (problem == .full && script.contains("echo 12")))
        }
        #expect(script.contains(Updates.line))
    }

    @Test func aShortTroubleWithTheNetworkPassesWithoutAWord() async throws {
        for code: Int32 in [10, 11] {
            try await releases { fake in
                let updates = fake.launch().updates
                await updates.check()
                updates.install()
                try await fake.ends(code, times: 3)
                #expect(updates.isInstalling && fake.launch().says == nil, "Nothing is installed during a pause")
                try await fake.until { fake.runs == 4 }
                #expect(fake.pauses == Updates.pauses && fake.pauses == fake.pauses.sorted())
                try await fake.ends(0, times: 1)
                #expect(updates.state == .none)
            }
        }
    }

    @Test func aLongTroubleIsSaid() async throws {
        try await releases { fake in
            let updates = fake.launch().updates, new = try #require(AppVersion("0.1.2"))
            await updates.check()
            updates.install()
            try await fake.ends(11, times: 4)
            try await fake.until { !updates.isInstalling }
            #expect(updates.state == .failed(new, .gitHub))
            try shot(updates, "gitHub")
            updates.install()
            try await fake.ends(10, times: 4)
            try await fake.until { !updates.isInstalling }
            #expect(updates.state == .failed(new, .unreachable), "This Mac says that it is online")
            try shot(updates, "unreachable")
            #expect(fake.runs == 8)
        }
    }

    @Test func offlineItTriesAgainByItself() async throws {
        try await releases { fake in
            let updates = fake.launch().updates, new = try #require(AppVersion("0.1.2"))
            await updates.check()
            fake.online = false
            updates.install()
            try await fake.ends(10, times: 4)
            try await fake.until { updates.state == .failed(new, .offline) }
            try await fake.until { fake.pauses.count > 6 }
            #expect(fake.runs == 4 && !updates.needsWayOut)
            try shot(updates, "offline")
            fake.online = true
            try await fake.until { updates.isInstalling && fake.runs == 5 }
            // Closed while it waits: it doesn't come back.
            fake.online = false
            try await fake.ends(10, times: 4)
            try await fake.until { updates.state == .failed(new, .offline) }
            updates.close()
            fake.online = true
            try await Task.sleep(for: .milliseconds(50))
            #expect(fake.runs == 8)
        }
    }

    @Test func twoFailuresOfferTheLineForTerminal() async throws {
        try await releases { fake in
            var updates = fake.launch().updates
            await updates.check()
            updates.install()
            fake.end?(13)
            #expect(!updates.needsWayOut)
            updates.install()
            #expect(!updates.needsWayOut)
            // The new one didn't start, and the old one is back.
            updates = fake.launch().updates
            #expect(updates.state == .ready(AppVersion("0.1.2")!) && updates.needsWayOut)
            updates.install()
            fake.end?(12)
            #expect(!updates.needsWayOut, "The disk is full for Terminal too")
            updates.install()
            fake.end?(1)
            #expect(updates.needsWayOut)
            try shot(updates, "way-out")
            @MainActor func height() -> CGFloat {
                NSHostingView(rootView: UpdateLine(updates: updates).frame(width: 328)).fittingSize.height
            }
            #expect(height() > 50)
            #expect(!fake.launch("0.1.2").updates.needsWayOut)
            #expect(!fake.launch().updates.needsWayOut, "Forgotten after an update")
        }
    }

    @Test func updateNowIsAClickRightAfterTheStart() async throws {
        try await releases { fake in
            let updates = fake.launch().updates
            updates.installNow()
            #expect(updates.isInstalling && fake.end != nil && fake.asked == 0)
            #expect(fake.launch().says == "Arrive is up to date. This is 0.1.1.")
            fake.end = nil
            fake.launch(nil).updates.installNow()
            #expect(fake.end == nil, "Never in a copy that the script wouldn't replace")
        }
    }

    @Test func filesOnTheNotchAreMentionedOnlyWhileThereAreAny() async throws {
        try await releases { fake in
            let updates = fake.launch().updates
            @MainActor func height(_ files: Bool) -> CGFloat {
                NSHostingView(rootView: UpdateLine(updates: updates, files: files).frame(width: 328)).fittingSize.height
            }
            #expect(UpdateLine.help(files: true).hasSuffix(" " + UpdateLine.filesNote))
            #expect(!UpdateLine.help(files: false).contains(UpdateLine.filesNote))
            #expect(UpdateLine.note(updates.state, files: true) == nil)
            await updates.check()
            #expect(UpdateLine.note(updates.state, files: true) == UpdateLine.filesNote)
            #expect(UpdateLine.note(updates.state, files: false) == nil)
            #expect((10...20).contains(height(true) - height(false)), "One short line")
            updates.install()
            #expect(height(true) == height(false), "Too late to choose")
            fake.end?(1)
            #expect((10...20).contains(height(true) - height(false)))
        }
    }

    /// The daily question may be on its way when the person clicks Update.
    @Test func anAnswerDuringTheUpdateChangesNothing() async throws {
        try await releases { fake in
            let updates = fake.launch().updates, new = try #require(AppVersion("0.1.2"))
            await updates.check()
            for late in ["0.1.1", "0.1.2", "0.1.3"] {
                fake.slow = true
                fake.latest = AppVersion(late)
                let question = Task { await updates.check() }
                while fake.answer == nil { await Task.yield() }
                updates.install()
                fake.answer?.resume()
                fake.answer = nil
                fake.slow = false
                _ = await question.value
                #expect(updates.state == .installing(new), "GitHub said \(late)")
                fake.end?(1)
                #expect(updates.state == .failed(new, .other))
            }
            #expect(fake.news == [new])
        }
    }

    /// The settings menu is drawn again only when it hears of a change.
    @Test func theMenuHearsOfEveryChange() async throws {
        try await releases { fake in
            let updates = fake.launch().updates
            fake.latest = AppVersion("0.1.1")
            var seen: [Bool] = []
            updates.onChange = { seen.append(updates.isOn) }
            updates.toggle()
            #expect(seen == [false])
            updates.onChange = { seen.append(updates.checking) }
            await updates.check(asked: true)
            #expect(seen == [false, true, false], "Also while there is no new version")
        }
    }

    /// A lock that Arrive holds must not live on in the script, or the new
    /// Arrive couldn't start.
    @Test func theScriptIsOnItsOwn() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ArU-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = folder.appendingPathComponent("update.log"), lock = folder.appendingPathComponent("lock").path
        let held = open(lock, O_RDWR | O_CREAT, 0o600) // Without O_CLOEXEC, on purpose.
        try #require(held >= 0 && flock(held, LOCK_EX | LOCK_NB) == 0)
        let pid = try Updates.spawn(["/bin/sh", "-c", "echo out; echo err >&2; read x; sleep 1; exit 7"], log: log)
        #expect(getsid(pid) == pid && getsid(pid) != getsid(0))
        close(held)
        let again = open(lock, O_RDWR)
        #expect(flock(again, LOCK_EX | LOCK_NB) == 0)
        close(again)
        let code = await Task.detached { Updates.wait(pid) }.value
        #expect(code == 7)
        #expect(try String(contentsOf: log, encoding: .utf8) == "out\nerr\n")
        #expect(try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int == 0o600)
        #expect(throws: (any Error).self) { try Updates.spawn(["/made-up/program"], log: log) }
    }

    @Test func theAlertOpensThePanel() throws {
        let event = NotchEvent(update: try #require(AppVersion("0.1.2")))
        #expect(event.title == "Arrive 0.1.2 is ready" && event.pill == nil && event.agentID == nil && event.key == nil)
        #expect(!event.important, "Never over a full-screen app")
    }
}
