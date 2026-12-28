import AppKit

/// Synchronous transport for MusicMonitor's background worker. Address the
/// existing process, never an app name or URL that could launch the player.
enum PlayerEvents {
    enum Failure: Error, Equatable {
        case denied, needsConsent, unavailable, timeout

        init(status: Int) {
            switch status {
            case Int(errAEEventNotPermitted): self = .denied
            case Int(errAEEventWouldRequireUserConsent): self = .needsConsent
            case Int(errAETimeout): self = .timeout
            default: self = .unavailable
            }
        }
    }

    private static func running(_ source: MusicSource, pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.bundleIdentifier == source.bundleID && app.isFinishedLaunching && !app.isTerminated
    }

    /// The first consent dialog can stay open indefinitely. Ask on a worker
    /// before the timed player request, and never prompt from the request itself.
    static func authorize(_ source: MusicSource, pid: pid_t, askUserIfNeeded: Bool = true) throws {
        guard !source.isBrowser, !Thread.isMainThread, pid > 0 else { throw Failure.unavailable }
        let target = Descriptor(processIdentifier: pid)
        guard let address = target.aeDesc, running(source, pid: pid) else { throw Failure.unavailable }
        let status = AEDeterminePermissionToAutomateTarget(address, kAECoreSuite, kAEGetData, askUserIfNeeded)
        if status != noErr { throw Failure(status: Int(status)) }
    }

    static func send(_ command: MusicCommand?, to source: MusicSource, pid: pid_t) throws -> MusicTrack? {
        guard !source.isBrowser, !Thread.isMainThread, pid > 0 else { throw Failure.unavailable }
        return try perform(command, to: source, pid: pid, running: {
            running(source, pid: pid)
        }) { event, remaining in
            let noPrompt = NSAppleEventDescriptor.SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))
            return try event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord, noPrompt],
                                       timeout: remaining)
        }
    }

    typealias Descriptor = NSAppleEventDescriptor

    static func perform(_ command: MusicCommand?, to source: MusicSource, pid: pid_t,
                        running: () -> Bool, uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                        deliver: (Descriptor, TimeInterval) throws -> Descriptor) throws -> MusicTrack? {
        guard !source.isBrowser else { throw Failure.unavailable }
        // Reading a track takes three events. Share a single deadline across all of them.
        let deadline = uptime() + 2
        let target = Descriptor(processIdentifier: pid)
        func request(_ suite: AEEventClass, _ id: AEEventID, object: Descriptor? = nil) throws -> Descriptor? {
            let event = Descriptor(eventClass: suite, eventID: id, targetDescriptor: target,
                                   returnID: AEReturnID(kAutoGenerateReturnID),
                                   transactionID: AETransactionID(kAnyTransactionID))
            if let object { event.setParam(object, forKeyword: keyDirectObject) }
            guard running() else { throw Failure.unavailable }
            let remaining = deadline - uptime()
            guard remaining > 0 else { throw Failure.timeout }
            let reply: Descriptor
            do {
                reply = try deliver(event, remaining)
            } catch {
                throw Failure(status: (error as NSError).code)
            }
            if let status = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value, status != 0 {
                if status == errAENoSuchObject, object != nil { return nil }
                throw Failure(status: Int(status))
            }
            return reply.paramDescriptor(forKeyword: keyDirectObject)
        }

        // The players' scripting dictionaries share the property and command
        // codes, but use different suites for playback control.
        if let command {
            let id = switch command {
            case .previous: "Prev"
            case .playPause: "PlPs"
            case .next: "Next"
            }
            _ = try request(code(source == .spotify ? "spfy" : "hook"), code(id))
            return nil
        }

        let state = try request(kAECoreSuite, kAEGetData, object: property("pPlS"))?.enumCodeValue
        guard state == code("kPSP") || state == code("kPSp") else { return nil }
        let track = try property("pTrk")
        func text(_ key: String) throws -> String {
            let value = try request(kAECoreSuite, kAEGetData, object: property(key, of: track))
            guard let value, value.descriptorType != typeType else { return "" } // missing value
            return value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let title = try text("pnam")
        guard !title.isEmpty else { return nil }
        return MusicTrack(source: source, title: title, artist: try text("pArt"),
                          isPlaying: state == code("kPSP"), canControl: true)
    }

    private static func property(_ name: String, of container: Descriptor = .null()) throws -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(.init(typeCode: typeProperty), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(.init(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(.init(typeCode: code(name)), forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        guard let specifier = record.coerce(toDescriptorType: typeObjectSpecifier) else {
            throw Failure.unavailable
        }
        return specifier
    }

    private static func code(_ value: String) -> OSType {
        value.utf8.reduce(0) { ($0 << 8) | OSType($1) }
    }
}
