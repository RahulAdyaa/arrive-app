import AppKit
import ArriveIPC
import UserNotifications

@MainActor
final class ArriveDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let defaults = UserDefaults.arrive
    private lazy var model = HubModel(defaults: defaults, downloadsAtFirst: true, soundOutput: SoundOutput())
    private let menu = MenuBarPresenter()
    private lazy var notch = NotchPanelPresenter(model: model)
    private lazy var details = DetailsPresenter(model: model)
    private lazy var setup = SetupPresenter(model: model)
    private lazy var shelfDrop = ShelfDrop(model: model)
    private var server: HubServer?
    private var errorMaintenance: ErrorTailMaintenance?

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.onClick = { [weak self] rect, screen in
            self?.model.stopRinging()
            self?.notch.resetPeek()
            self?.details.toggle(anchor: rect, screen: screen)
            self?.notch.refreshWave()
        }
        menu.onAlternateClick = { [weak self] in self?.model.stopRinging(); self?.contextMenu() }
        notch.onClick = { [weak self] rect, screen in
            guard let self else { return }
            self.details.toggle(anchor: rect, screen: screen, fromHeight: self.notch.handoffHeight)
            self.notch.refreshWave()
        }
        notch.onViewLog = { [weak self] key, rect, screen in
            guard let self else { return }
            self.details.show(anchor: rect, screen: screen, fromHeight: self.notch.handoffHeight, logKey: key)
            self.notch.refreshWave()
        }
        notch.detailsVisible = { [weak self] in
            self?.details.isVisible == true
        }
        details.onClose = { [weak self] in
            self?.notch.updateRing()
        }
        model.onRingChange = { [weak self] in self?.notch.updateRing() }
        model.onEvent = { [weak self] event in self?.notch.enqueue(event) }
        model.onSetup = { [weak self] in
            self?.notch.resetPeek()
            self?.details.close()
            self?.setup.show(first: false)
        }
        model.onAddDownloadFolder = { [weak self] in self?.addDownloadFolder() }
        model.onChange = { [weak self] in self?.refresh() }
        if Bundle.main.bundleURL.pathExtension == "app" {
            UNUserNotificationCenter.current().delegate = self
        }
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(applicationDeactivated(_:)),
            name: NSWorkspace.didDeactivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(willSleep),
            name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displaysChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displaySleep),
            name: NSWorkspace.screensDidSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayWake),
            name: NSWorkspace.screensDidWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(waveOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(powerModeChanged),
            name: .NSProcessInfoPowerStateDidChange, object: nil)
        do {
            let paths = try HubPaths()
            let receiver = HubServer(paths: paths, onReveal: { [weak model] key, seq, available in
                DispatchQueue.main.async {
                    model?.updateReveal(key, seq: seq, available: available)
                }
            }, onOrigin: { [weak model] key, origin in
                DispatchQueue.main.async { model?.setOrigin(key, SourceApp.of(origin.pid, tty: origin.tty)) }
            }) { [weak model] activity in
                try DispatchQueue.main.sync {
                    guard let model else { throw HubError.disconnected }
                    return try model.accept(activity)
                }
            }
            try receiver.start()
            // Only the process holding the profile lock may manage its history.
            model.paths = paths
            model.agents.start(paths)
            model.agents.finder = { AgentFinder.found() }
            model.agents.findAgents()
            model.agents.codex = .real
            model.agents.checkCodex()
            model.startMusicIfEnabled()
            // Shown when the panel opens below. Only a person's own click gets here.
            if let news = model.updates.start(Updates.bundled, folder: paths.directory) { model.showNotice(news) }
            if CommandLine.arguments.dropFirst().first == "--update-now" { model.updates.installNow() }
            do { try model.installClocks(ClockEngine(paths: paths)) }
            catch { model.showNotice("Couldn’t restore timers and alarms. Check the Arrive folder.") }
            model.onReveal = { [weak receiver] key, seq in receiver?.reveal(key, seq: seq) }
            server = receiver
            errorMaintenance = ErrorTailMaintenance(paths: paths)
        } catch {
            model.problem = "Couldn’t start the receiver. \(error.localizedDescription)"
        }
        notch.checkDisplayPower()
        refresh()
        // A recovery notice would otherwise expire while the panel is closed.
        let firstLaunch = model.beginFirstLaunch()
        if model.problem != nil || model.notice != nil {
            DispatchQueue.main.async { [weak self] in self?.showDetails() }
        } else if firstLaunch {
            DispatchQueue.main.async { [weak self] in self?.setup.show(first: true) }
        }
    }

    /// The panel would lie above the picker, so it comes back afterwards.
    private func addDownloadFolder() {
        details.close()
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = true
        picker.prompt = "Add"
        picker.message = "Choose folders where your browsers save files. A folder inside one has to be added too."
        NSApp.activate()
        picker.begin { [weak self] answer in
            guard answer == .OK, let self else { return }
            self.model.addDownloadFolders(picker.urls)
            self.showDetails()
        }
    }

    private func showDetails() {
        guard let (rect, screen) = menu.location else { return }
        notch.resetPeek()
        details.show(anchor: rect, screen: screen)
        notch.refreshWave()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDetails()
        return true
    }

    @objc private func applicationDeactivated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if app.bundleIdentifier == "com.apple.systempreferences" {
            model.leftPrivacySettings { notch.retryWave() }
        }
        if app.activationPolicy == .regular {
            model.agents.hostLeftForeground(pid: app.processIdentifier, bundle: app.bundleIdentifier, launched: app.launchDate)
        }
    }

    @objc private func displaySleep() { notch.setDisplayAsleep(true) }
    @objc private func displayWake() { notch.setDisplayAsleep(false) }
    @objc private func waveOptionsChanged() { notch.refreshWave() }
    // macOS posts this one from a background queue.
    @objc private nonisolated func powerModeChanged() {
        Task { @MainActor in self.notch.refreshWave() }
    }

    @objc private func willSleep() {
        model.willSleep()
        notch.refreshWave()
    }

    @objc private func didWake() {
        // Revalidate the notch before allowing a tap to reopen.
        notch.checkDisplayPower()
        model.didWake()
        errorMaintenance?.didWake()
        displaysChanged()
    }

    @objc private func displaysChanged() {
        notch.resetPeek()
        notch.refreshWave()
        details.close(animated: false)
        model.tick()
        refresh()
    }

    private func refresh() {
        let summary = Summary(model)
        menu.refresh(summary, notchEnabled: !model.hideNotch)
        // Keep the camera-only hover target available for an empty list or
        // completed jobs. The resting surface ignores all mouse clicks.
        notch.refresh(summary: summary, visible: !model.hideNotch)
        shelfDrop.sync()
    }

    private func contextMenu() {
        notch.resetPeek()
        details.close()
        let popup = NSMenu()
        func add(_ name: String, _ action: Selector, _ key: String = "") {
            let item = popup.addItem(withTitle: name, action: action, keyEquivalent: key)
            item.target = self
        }
        add("Show Arrive", #selector(showFromMenu))
        add(model.hideNotch ? "Show Notch Panel" : "Hide Notch Panel", #selector(togglePanel))
        popup.addItem(.separator())
        add("Quit Arrive", #selector(quit), "q")
        menu.item.menu = popup
        menu.item.button?.performClick(nil)
        menu.item.menu = nil
    }

    @objc private func showFromMenu() { DispatchQueue.main.async { [weak self] in self?.showDetails() } }
    @objc private func togglePanel() { model.toggleNotch() }
    @objc private func quit() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.terminationReply(for: NSAppleEventManager.shared().currentAppleEvent,
                              warning: model.quitWarning, updating: model.updates.isInstalling) { warning in
            sender.activate()
            let alert = NSAlert()
            alert.messageText = "Quit Arrive?"
            alert.informativeText = warning
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            return alert.runModal() == .alertFirstButtonReturn
        }
    }

    static func terminationReply(for event: NSAppleEventDescriptor?, warning: String?, updating: Bool = false,
                                 confirm: (String) -> Bool) -> NSApplication.TerminateReply {
        guard let warning else { return .terminateNow }
        // The update asks with an event, and the new Arrive restores the clocks.
        // The person's own ⌘Q has none. A download can still fail after that,
        // and then no new Arrive opens.
        if updating, event?.eventClass == kCoreEventClass, event?.eventID == kAEQuitApplication { return .terminateNow }
        // Only the system session ending bypasses confirmation. An ordinary
        // quit, including Quit All, still protects the user's pending clocks.
        if let event, event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication,
           let reason = event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason)) {
            let code = reason.descriptorType == typeType ? reason.typeCodeValue : reason.enumCodeValue
            switch code {
            case kAEReallyLogOut, kAELogOut, kAERestart, kAEShutDown: return .terminateNow
            default: break
            }
        }
        return confirm(warning) ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        errorMaintenance = nil
        notch.disableWave()
        model.stop()
        server?.stop()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        notification.request.content.sound == nil ? [.banner] : [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse) async {
        await MainActor.run { showDetails() }
    }
}
