import Darwin
import Foundation

@MainActor protocol NowPlayingProviding: AnyObject {
    var onChange: ((NowPlayingItem?) -> Void)? { get set }
    func start()
    func stop()
    func perform(_ command: MusicCommand, on item: NowPlayingItem)
    /// Answers once, and only with a usable picture. The latest request wins.
    func cover(_ reply: @escaping (NowPlayingPicture) -> Void)
    /// Everything this app's processes report, picked by macOS or not. Nil if
    /// it can't be read. Never a way to send anything.
    func songs(of bundleID: String) async -> [NowPlayingItem]?
    /// Like `cover`, but of this process.
    func cover(of bundleID: String, pid: pid_t, _ reply: @escaping (NowPlayingPicture) -> Void)
}

extension NowPlayingProviding {
    func cover(_ reply: @escaping (NowPlayingPicture) -> Void) {}
    func songs(of bundleID: String) async -> [NowPlayingItem]? { nil }
    func cover(of bundleID: String, pid: pid_t, _ reply: @escaping (NowPlayingPicture) -> Void) {}
}

/// A cover together with the item macOS reported in the same reply.
typealias NowPlayingPicture = (item: NowPlayingItem, cover: SongCover)

@MainActor final class NowPlayingAdapter: NowPlayingProviding {
    var onChange: ((NowPlayingItem?) -> Void)?
    private let worker: NowPlayingWorker
    private var generation: UUID?
    private var coverRequest: UUID?

    init(contents: URL = Bundle.main.bundleURL.appendingPathComponent("Contents")) {
        worker = NowPlayingWorker(contents: contents)
    }

    func start() {
        guard generation == nil else { return }
        let id = UUID()
        generation = id
        worker.start { [weak self] item in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == id else { return }
                self.onChange?(item)
            }
        }
    }

    func stop() {
        guard generation != nil else { return }
        generation = nil
        worker.stop()
        onChange?(nil)
    }

    func perform(_ command: MusicCommand, on item: NowPlayingItem) {
        if generation != nil { worker.perform(command, on: item) }
    }

    /// Whether a press is still on its way. Until then others are dropped.
    var isPressing: Bool { worker.isPressing }

    func songs(of bundleID: String) async -> [NowPlayingItem]? {
        guard let id = generation else { return nil }
        let found = await withCheckedContinuation { done in
            worker.songs(of: bundleID) { done.resume(returning: $0) }
        }
        return generation == id ? found : nil
    }

    func cover(_ reply: @escaping (NowPlayingPicture) -> Void) { picture(of: nil, reply) }

    func cover(of bundleID: String, pid: pid_t, _ reply: @escaping (NowPlayingPicture) -> Void) {
        picture(of: (bundleID, pid), reply)
    }

    private func picture(of app: (String, pid_t)?, _ reply: @escaping (NowPlayingPicture) -> Void) {
        guard let id = generation else { return }
        let request = UUID()
        coverRequest = request
        worker.cover(of: app) { [weak self] found in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == id, self.coverRequest == request else { return }
                reply(found)
            }
        }
    }

    deinit { worker.stop() }
}

/// All mutable state, process launches and shutdowns live on this queue.
/// The bundled guard also owns its Perl child if the app exits abruptly.
private final class NowPlayingWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Arrive.now-playing", qos: .userInitiated)
    private let contents: URL
    private let limit = 65_536
    private var stream: Process?
    private var reader: DispatchSourceRead?
    private var request: Process?
    private var covering: Reading?
    private var asking: Reading?
    private var sending: NowPlayingItem?
    private var pending: NowPlayingItem?
    private var line = Data()
    private var decoder = NowPlayingDecoder()
    private var current: NowPlayingItem?
    private var publish: (@Sendable (NowPlayingItem?) -> Void)?
    private var requestFailures = 0
    private var failed = false

    init(contents: URL) { self.contents = contents }

    var isPressing: Bool { queue.sync { request != nil } }

    private func process(_ arguments: [String], output: Pipe?) -> Process {
        let task = Process()
        task.executableURL = contents.appendingPathComponent("MacOS/ArriveNowPlaying")
        task.arguments = [contents.appendingPathComponent("Resources/mediaremote-adapter.pl").path,
                          contents.appendingPathComponent("Frameworks/MediaRemoteAdapter.framework").path] + arguments
        task.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output ?? FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        return task
    }

    func start(_ publish: @escaping @Sendable (NowPlayingItem?) -> Void) {
        queue.async { [self] in
            guard !failed else { publish(nil); return }
            self.publish = publish
            let pipe = Pipe()
            let input = pipe.fileHandleForReading
            let fd = input.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else { fail(); return }
            let task = process(["stream"], output: pipe)
            task.terminationHandler = { [weak self] child in self?.ended(child) }
            do { try task.run() } catch { fail(); return }
            stream = task
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setCancelHandler { try? input.close() }
            source.setEventHandler { [weak self] in
                guard let self, self.stream === task else { return }
                self.read(fd)
            }
            reader = source
            source.resume()
        }
    }

    private func ended(_ task: Process) {
        queue.async { [self] in
            // Even a clean exit is unexpected while the stream is requested.
            if stream === task { fail() }
        }
    }

    private func read(_ fd: Int32) {
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = Darwin.read(fd, &bytes, bytes.count)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { fail(); return }
        for byte in bytes.prefix(count) {
            if byte == 10 {
                do {
                    let item = try decoder.stream(line)
                    line.removeAll(keepingCapacity: true)
                    if item != current {
                        if let pending, item.map({ pending.permits($0) }) != true { self.pending = nil }
                        current = item
                        publish?(item)
                    }
                } catch { fail(); return }
            } else {
                guard line.count < limit else { fail(); return }
                line.append(byte)
            }
        }
    }

    func perform(_ command: MusicCommand, on item: NowPlayingItem) {
        queue.async { [self] in
            guard stream?.isRunning == true, let current, item.permits(current, command) else { return }
            // The stream can acknowledge a pause while send is still exiting.
            // Keep one click on the newly observed state, never a duplicate.
            // Any other press during a command is dropped.
            if request != nil {
                if command == .playPause, let sending, sending.sameItem(as: item), sending.playing != item.playing {
                    pending = item
                }
                return
            }
            run(["get"], command, for: item, query: true)
        }
    }

    private func run(_ arguments: [String], _ command: MusicCommand, for item: NowPlayingItem, query: Bool) {
        let output = query ? Pipe() : nil
        let task = process(arguments, output: output)
        // waitUntilExit can stall a worker thread after the process has
        // already exited. Join its termination notification with pipe EOF.
        let exited = DispatchGroup()
        exited.enter()
        task.terminationHandler = { _ in exited.leave() }
        let end = ContinuousClock.now + .milliseconds(800)
        do { try task.run() } catch {
            exited.leave()
            dropRequest()
            return
        }
        request = task
        sending = query || command != .playPause ? nil : item
        // The guard has its own shorter command timeout. A stalled query
        // must never become a late send, even if the helper misbehaves.
        queue.asyncAfter(deadline: .now() + .milliseconds(800)) { [weak self] in
            if self?.request === task { self?.dropRequest() }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, limit, queue] in
            var data = Data()
            if let input = output?.fileHandleForReading {
                defer { try? input.close() }
                do {
                    while let chunk = try input.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
                        data.append(chunk)
                        if data.count > limit { self?.endedRequest(task); return }
                    }
                } catch { self?.endedRequest(task); return }
            }
            let response = query ? data : nil
            exited.notify(queue: queue) { [weak self] in
                self?.finished(task, command, item: item, end: end, response: response)
            }
        }
    }

    private func endedRequest(_ task: Process) {
        queue.async { [self] in
            if request === task { dropRequest() }
        }
    }

    // A slow or malformed command response invalidates just this click.
    // Detach the task first so late reads and timeouts cannot count twice.
    private func dropRequest() {
        let task = request
        request = nil
        pending = nil
        sending = nil
        if let task, task.isRunning { task.terminate() }
        requestFailures += 1
        if requestFailures >= 3 { fail() }
    }

    private func finished(_ task: Process, _ command: MusicCommand, item: NowPlayingItem, end: ContinuousClock.Instant, response: Data?) {
        guard request === task else { return }
        guard stream?.isRunning == true else { fail(); return }
        guard task.terminationStatus == 0, ContinuousClock.now < end else { dropRequest(); return }
        request = nil
        sending = nil
        guard let response else {
            requestFailures = 0
            defer { pending = nil }
            if let pending, let current, pending.permits(current) {
                run(["get"], .playPause, for: pending, query: true)
            }
            return
        }
        let fresh: NowPlayingItem?
        do { fresh = try NowPlayingDecoder.snapshot(response) }
        catch { dropRequest(); return }
        guard ContinuousClock.now < end else { dropRequest(); return }
        // The unfiltered query and the latest stream must still agree.
        // Never let an old snapshot overwrite a newer stream transition.
        guard let current, item.permits(current, command) else { requestFailures = 0; return }
        guard let fresh, item.permits(fresh, command), let number = item.number(for: command),
              [0, 1, 4, 5].contains(number) else {
            requestFailures = 0
            self.current = fresh
            publish?(fresh)
            return
        }
        // A successful get alone must not mask consecutive send failures.
        run(["send", String(number)], command, for: item, query: false)
    }

    /// One read beside the stream and the buttons. It has its own process and
    /// limits, and a slow, large or broken one never counts against either.
    private final class Reading {
        let task: Process
        private var reply: ((Data?) -> Void)?

        init(_ task: Process, _ reply: @escaping (Data?) -> Void) {
            self.task = task
            self.reply = reply
        }

        /// Answers once.
        func finish(_ data: Data?) {
            let reply = reply
            self.reply = nil
            if task.isRunning { task.terminate() }
            reply?(data)
        }
    }

    private typealias Slot = ReferenceWritableKeyPath<NowPlayingWorker, Reading?>

    /// The newest read in a slot replaces the one before it.
    private func read(_ arguments: [String], in slot: Slot, limit: Int, within wait: DispatchTimeInterval,
                      _ reply: @escaping (Data?) -> Void) {
        guard stream?.isRunning == true else { reply(nil); return }
        drop(slot)
        let output = Pipe()
        let reading = Reading(process(arguments, output: output), reply)
        do { try reading.task.run() } catch { reading.finish(nil); return }
        self[keyPath: slot] = reading
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            if self?[keyPath: slot] === reading { self?.drop(slot) }
        }
        DispatchQueue.global(qos: .utility).async { [weak self, queue] in
            let input = output.fileHandleForReading
            defer { try? input.close() }
            var data = Data()
            while let chunk = try? input.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
                data.append(chunk)
            }
            queue.async { [weak self] in
                guard let self, self[keyPath: slot] === reading else { return }
                self[keyPath: slot] = nil
                reading.finish(data)
            }
        }
    }

    private func drop(_ slot: Slot) {
        let reading = self[keyPath: slot]
        self[keyPath: slot] = nil
        reading?.finish(nil)
    }

    func cover(of app: (id: String, pid: pid_t)?, _ reply: @escaping @Sendable (NowPlayingPicture) -> Void) {
        queue.async { [self] in
            read(["cover"] + (app.map { [$0.id] } ?? []), in: \.covering, limit: NowPlayingDecoder.pictureLimit,
                 within: .milliseconds(1500)) { data in
                guard let data else { return }
                // Decoding a large picture must not hold up a button.
                DispatchQueue.global(qos: .utility).async {
                    if let found = NowPlayingDecoder.picture(data, of: app?.pid) { reply(found) }
                }
            }
        }
    }

    func songs(of app: String, _ reply: @escaping @Sendable ([NowPlayingItem]?) -> Void) {
        queue.async { [self] in
            read(["get", app], in: \.asking, limit: limit, within: .milliseconds(800)) { data in
                reply(data.flatMap { try? NowPlayingDecoder.songs($0) })
            }
        }
    }

    func stop() { queue.async { [self] in close() } }

    private func fail() {
        failed = true
        publish?(nil)
        close()
    }

    private func close() {
        publish = nil
        reader?.cancel()
        reader = nil
        // Reap before a queued wake or opt-in can open the next stream.
        let children = [request, covering?.task, asking?.task, stream].compactMap { $0 }
        request = nil
        drop(\.covering)
        drop(\.asking)
        pending = nil
        sending = nil
        stream = nil
        for task in children where task.isRunning { task.terminate() }
        for task in children { task.waitUntilExit() }
        current = nil
        decoder = NowPlayingDecoder()
        line = Data()
    }
}
