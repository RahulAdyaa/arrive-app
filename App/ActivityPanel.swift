import SwiftUI
import HubCore

/// Only a click on a failed, locally wrapped command may load captured stderr.
struct CapturedLog {
    let title: String
    let text: String

    @MainActor init?(key: ActivityKey, model: HubModel) {
        guard key.terminalSource == .run, let job = model.store.records[key]?.activity,
              job.state == .failed, let text = ErrorTail.read(id: key.id, paths: model.paths)
        else { return nil }
        title = model.displayName(job)
        self.text = text
    }
}

struct ActivityPanel: View {
    @ObservedObject var model: HubModel
    var limit = CGSize(width: NotchPlacement.menuWidth, height: 600)
    var close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    var solid = false
    var glass: GlassLook?
    @Environment(\.colorScheme) private var scheme
    var increasedContrast = false
    var snapshotDate: Date?
    var playbackEnabled = true
    var log: CapturedLog?
    var back: () -> Void = {}
    @Environment(\.displayScale) private var scale
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var standardRow: CGFloat = 44
    @State private var clockEntry: ClockEntry?
    @State private var confirmMusicWave = false
    @State private var showAgents = false
    @State private var confirmAnySound = false
    private var rowHeight: CGFloat { typeSize.isAccessibilitySize ? max(60, standardRow) : standardRow }

    private var group: WaitGroup? { model.store.group }
    private var selectable: Bool { group == nil && model.selectable.count >= 2 }
    private var rowCount: Int { model.visible.count + (model.stopwatch == nil ? 0 : 1) }
    var heading: String {
        let waiting = model.agents.waiting.count
        if waiting > 0 { return waiting == 1 ? "1 needs you" : "\(waiting) need you" }
        if let group { return group.headline }
        if model.runningJobCount > 0 { return "\(model.runningJobCount) running" }
        if model.stopwatch != nil || model.clockCount > 0 || model.visible.allSatisfy({ $0.activity.key.isClock }) { return "Arrive" }
        return "Recent jobs"
    }

    private var hasPlayer: Bool { model.player != nil }
    private var scrollAll: Bool {
        !model.shelf.files.isEmpty || !model.agents.answers.pending.isEmpty || !model.agents.rows.isEmpty || !model.agents.usage.rows.isEmpty || rowHeight > 52 || limit.height < (hasPlayer ? 430 : rowCount == 0 ? 380 : 240)
    }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        Group {
            if let log {
                logView(log)
            } else if scrollAll {
                ViewThatFits(in: .vertical) {
                    contents.fixedSize(horizontal: false, vertical: true)
                    ScrollView { contents }.frame(height: limit.height)
                }.frame(maxHeight: limit.height)
            } else {
                contents.frame(maxHeight: limit.height)
            }
        }
        .environment(\.glass, glass)
        .tint(glass.text(.accentColor, scheme))
        .frame(width: min(NotchPlacement.menuWidth, limit.width))
        .fixedSize(horizontal: false, vertical: true)
        .background {
            if solid {
                Color(nsColor: .windowBackgroundColor)
            } else if glass == nil {
                Rectangle().fill(.regularMaterial)
            }
        }
        .clipShape(shape)
        // The window keeps its own shadow. It would trace the glass's shadow
        // as a box, so that one is cut off.
        .background { if let glass { Color.clear.glass(glass, in: shape, scheme).clipShape(shape) } }
        .overlay {
            // Glass brings its own rim.
            if glass == nil { shape.strokeBorder(increasedContrast ? Color.primary.opacity(0.58) : Color(nsColor: .separatorColor),
                               lineWidth: 1 / scale).allowsHitTesting(false) }
        }
        .controlSize(.regular)
        .onExitCommand(perform: close)
        .tint(.accentColor)
        .sheet(isPresented: $showAgents) { AgentSettings(model: model) }
        .sheet(item: $clockEntry) { ClockEntrySheet(entry: $0, model: model) }
        .sheet(isPresented: $confirmAnySound) {
            MusicWaveSheet(anySound: true) {
                if !model.showAnySound { model.toggleAnySound() }
            }
        }
        .sheet(isPresented: $confirmMusicWave) {
            MusicWaveSheet {
                model.confirmMusicWave()
            }
        }
    }

    private func logView(_ log: CapturedLog) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                SmallButton("chevron.left", "Back to Jobs", action: back)
                Text(verbatim: log.title).font(.headline).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                SmallButton("xmark.circle.fill", "Close Panel", action: close)
            }
            ringing
            Divider()
            ScrollView {
                Text(verbatim: log.text)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityLabel("Captured error output")
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(16)
        .frame(height: min(240, limit.height))
    }

    private var contents: some View {
        VStack(spacing: 8) {
            header
            ringing
            if let error = model.problem {
                Text(error).font(.callout).foregroundStyle(glass.text(.red, scheme))
            } else {
                UpdateLine(updates: model.updates, files: !model.shelf.files.isEmpty)
                ForEach(model.agents.answers.pending) { ask in
                    AnswerCard(ask: ask, row: model.agents.rows.first { $0.id == ask.provider.rawValue + ":" + ask.session },
                               answers: model.agents.answers) { id in
                        if model.agents.open(id) { close() }
                    }
                }
                if !model.agents.rows.isEmpty {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        VStack(spacing: 3) {
                            // A row with a request is on its card.
                            ForEach(model.agents.rows.filter { !$0.canAnswer }) { row in
                                HStack(spacing: 6) {
                                    let grouped = model.inGroup(row.groupKey)
                                    AgentLine(row: row, now: snapshotDate ?? context.date, grouped: grouped) { id in
                                        if model.agents.open(id) { close() }
                                    }
                                    if selectable && row.isActive {
                                        GroupChoice(model: model, key: row.groupKey, title: row.spokenName)
                                    }
                                }
                            }
                        }
                    }
                }
                let usage = model.agents.usage.rows
                if !usage.isEmpty { UsageStrip(rows: usage) }
                if group == nil { player }
                if rowCount > 0 || group != nil || selectable {
                    jobs
                    if group != nil { player }
                }
                if !model.shelf.files.isEmpty { ShelfView(shelf: model.shelf, files: model.shelf.files) }
                if rowCount == 0 && group == nil {
                    if !hasPlayer && model.agents.rows.isEmpty && model.shelf.files.isEmpty { empty }
                    PanelClockShortcuts(model: model, width: min(limit.width, NotchPlacement.menuWidth) - 32,
                                        open: { clockEntry = $0 })
                }
            }
            if let notice = model.notice {
                Text(notice).font(.footnote).foregroundStyle(.second)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }
        }
        .padding(16)
        .animation(reduced ? nil : .smooth(duration: 0.28), value: group != nil)
        .animation(.smooth(duration: 0.2), value: model.notice)
    }

    private var headingView: some View {
        HStack(spacing: 8) {
            if group == nil {
                ArriveMark(header: true).frame(width: 15, height: 15)
                    .accessibilityHidden(true)
            }
            Text(heading)
                .font(typeSize.isAccessibilitySize ? .title2.weight(.semibold) :
                      (group == nil ? .headline : .title3.weight(.semibold)))
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(reduced ? .opacity : .numericText())
                .animation(.smooth(duration: 0.26), value: heading)
        }
    }

    /// The word is what people look for. The gear alone is for when it doesn't fit.
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            ForEach([HeaderForm.named, .gear], id: \.self) { form in
                HStack(spacing: 8) {
                    headingView.fixedSize()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    tools(named: form == .named).fixedSize()
                }
                .preference(key: HeaderForm.Key.self, value: form)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack { Spacer(); tools(named: true) }
                headingView
            }
            .preference(key: HeaderForm.Key.self, value: .stacked)
        }
    }

    // Stay reachable even when the ringing clock is outside the scroll viewport.
    @ViewBuilder private var ringing: some View {
        if let ring = model.ringing {
            HStack(spacing: 6) {
                Image(systemName: ring.key.clockSymbol ?? "timer")
                    .foregroundStyle(.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ring.headline).font(.headline).lineLimit(1)
                    Text(ring.title).font(.caption).foregroundStyle(.second).lineLimit(1)
                    if let subtitle = ring.subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.second)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Button("Stop") {
                    if model.ringing?.key == ring.key { model.stopRinging() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .accessibilityLabel("Stop \(ring.title)")
            }
        }
    }

    private var addClock: some View {
        let full = model.clockCount >= ClockEngine.limit
        return Menu {
            Group {
                TimerPresets(model: model) { clockEntry = .timer }
                Button("Alarm…") { clockEntry = .alarm }
            }
            .disabled(full || model.problem != nil)
            Button("Stopwatch") { model.startStopwatch() }
                .disabled(model.stopwatch != nil || model.problem != nil)
        } label: {
            Image(systemName: "plus").imageScale(.medium)
                .foregroundStyle(.second)
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Add a Timer, Alarm or Stopwatch")
        .help(full ? "Five timers or alarms are already pending" : "Add a timer, alarm or stopwatch")
    }

    /// What the button behind the word or the gear opens.
    @ViewBuilder private var settings: some View {
        Button("Connect Agents…") { showAgents = true }
        Button("Set Up Arrive…") { model.onSetup?() }
        Divider()
        Menu("Agents") {
            Toggle("Agent Sounds", isOn: Binding(get: { model.agents.sounds }, set: { _ in model.agents.toggleSounds() }))
            Toggle("Remind Me Again", isOn: Binding(get: { model.agents.reminds }, set: { _ in model.agents.toggleReminders() }))
                .help("Calls again when an agent still waits for you, or has finished and you haven’t looked.")
            Toggle("Show Agent Titles", isOn: Binding(get: { model.agents.titles }, set: { _ in model.agents.toggleTitles() }))
        }
        Menu("Music and Sound") {
            Toggle("Show Music", isOn: Binding(get: { model.showMusic }, set: { _ in model.toggleMusic() }))
            if #available(macOS 14.2, *) {
                Toggle("Show Any Sound", isOn: Binding(
                    get: { model.showAnySound },
                    set: { enabled in
                        if enabled { confirmAnySound = true }
                        else if model.showAnySound { model.toggleAnySound() }
                    }))
                Toggle("Show Now Playing", isOn: Binding(
                    get: { model.showNowPlaying },
                    set: { enabled in
                        if model.showAnySound && enabled != model.showNowPlaying { model.toggleNowPlaying() }
                    }))
                    .disabled(!model.showAnySound)
                    .help(model.showAnySound ? PlaybackSetup.nowPlayingDisclosure : "Turn on Show Any Sound first.")
            }
            Toggle("Show Music Wave", isOn: Binding(
                get: { model.showMusicWave },
                set: { enabled in
                    if enabled { confirmMusicWave = true }
                    else if model.showMusicWave { model.toggleMusicWave() }
                }))
                .disabled(!model.showMusic)
            if model.showMusicWave && !model.chromeWaveEnabled {
                Button("Enable Chrome Wave…") { confirmMusicWave = true }
            }
            if model.showMusic { Text(MusicWaveSheet.coverWarning) }
            if model.showMusic, let help = model.musicPermissionHelp {
                Text(verbatim: help)
                Button("Dismiss Music Help") { model.dismissMusicHelp() }
            }
        }
        Menu("Files and Downloads") {
            Toggle("Keep Files on the Notch", isOn: Binding(get: { model.showShelf }, set: { _ in model.toggleShelf() }))
                .help("Drag files to the notch, then drag them out of this panel.")
            if model.showShelf { Button("Keep Copied Files") { model.keepCopiedFiles() } }
            Toggle("Show Downloads From Any Browser", isOn: Binding(
                get: { model.showBrowserDownloads }, set: { _ in model.toggleBrowserDownloads() }))
                .help(model.downloadFoldersLine)
            if model.showBrowserDownloads {
                Menu("Download Folders") {
                    Text("Downloads is always included")
                    ForEach(model.downloadFolders, id: \.path) { folder in
                        Button("Remove " + (folder.path as NSString).abbreviatingWithTildeInPath) { model.removeDownloadFolder(folder) }
                    }
                    Divider()
                    Button("Add Folder…") { model.onAddDownloadFolder?() }
                        .disabled(model.downloadFolders.count >= HubModel.mostDownloadFolders)
                }
            }
            Toggle("Show download file names", isOn: Binding(
                get: { model.showDownloadFileNames }, set: { _ in model.toggleDownloadFileNames() }))
        }
        Menu("General") {
            if NotchPlacement.isOnThisMac {
                Toggle("Show Notch Panel", isOn: Binding(get: { !model.hideNotch }, set: { _ in model.toggleNotch() }))
            } else {
                Text("No display with a notch. Arrive is in the menu bar.")
            }
            Toggle("Notifications", isOn: Binding(get: { model.notificationsOn }, set: { _ in model.toggleNotifications() }))
            Button("Send Test Notification", action: model.testNotification)
                .disabled(!model.notificationsOn)
            Toggle("Prevent Idle Sleep for Jobs and Timers", isOn: Binding(get: { model.keepAwake }, set: { _ in model.toggleAwake() }))
            Divider()
            Button("Clear Time Estimates", role: .destructive, action: model.clearTimeEstimates)
                .disabled(model.paths == nil)
        }
        Divider()
        if let version = model.updates.current {
            Text(verbatim: "Arrive \(version)")
            Button("Check for Updates") { Task { await model.updates.check(asked: true) } }
                .disabled(model.updates.checking || model.updates.isInstalling)
            Toggle("Check for Updates Every Day", isOn: Binding(get: { model.updates.isOn }, set: { _ in model.updates.toggle() }))
                .help("Asks GitHub for the newest version. Nothing about you or your Mac is sent along.")
            Divider()
        }
        Menu("For Developers") {
            Button(action: model.tryTwoJobs) { Label("Try Two Jobs", systemImage: "play") }
                .disabled(model.problem != nil || model.store.group != nil)
            Button(action: model.copyExample) { Label("Copy Example Command", systemImage: "doc.on.doc") }
        }
        Button("Quit Arrive") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    private func tools(named: Bool) -> some View {
        HStack(spacing: 8) {
            if model.preventingIdleSleep {
                Image(systemName: "cup.and.saucer.fill")
                    .foregroundStyle(.second).help("Preventing idle sleep")
            }
            if rowCount > 0 || group != nil { addClock }
            Menu { settings } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gearshape").imageScale(.medium)
                    if named { Text("Settings") }
                }
                .foregroundStyle(.second)
                .contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Settings").help("Settings")
            SmallButton("xmark.circle.fill", "Close Panel", action: close)
        }
        .font(.body)
        .symbolRenderingMode(.hierarchical)
        .foregroundStyle(.second)
    }

    @ViewBuilder private var player: some View {
        if let player = model.player {
            let link = model.place(player).map { place in
                SourceLink(label: place.label) { if playbackEnabled, model.open(player) { close() } }
            }
            SongView(player: player, reach: 94, live: playbackEnabled, wave: model.openWave, link: link) { command in
                guard playbackEnabled else { return }
                model.press(command, on: player)
            }
            .padding(.top, 4)
            .padding(.bottom, 8)
            .allowsHitTesting(playbackEnabled)
        }
    }

    private var empty: some View {
        VStack(spacing: 4) {
            Text("Nothing running")
                .font(typeSize.isAccessibilitySize ? .title2.bold() : .headline)
            Text(model.emptyDescription)
                .font(typeSize.isAccessibilitySize ? .body : .callout)
                .foregroundStyle(.second)
            if model.agents.enabled.isEmpty && model.paths != nil {
                Button("See your agents here") { model.onSetup?() }
                    .buttonStyle(.link).font(.callout)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
    }

    private func jobRows(_ records: ArraySlice<ActivityRecord>, selectable: Bool,
                         followedByStopwatch: Bool = false) -> some View {
        ForEach(records, id: \.activity.key) { record in
            JobRow(model: model, record: record, selectable: selectable, snapshotDate: snapshotDate, close: close)
                .frame(minHeight: rowHeight)
                .overlay(alignment: .bottom) {
                    if followedByStopwatch || record.activity.key != records.last?.activity.key {
                        Divider().padding(.leading, 24)
                    }
                }
        }
    }

    private var jobs: some View {
        let count = model.selected.count
        let split = model.stopwatch == nil ? model.visible.count : model.stopwatchInsertionIndex
        let rows = LazyVStack(spacing: 0) {
            jobRows(model.visible[..<split], selectable: selectable, followedByStopwatch: model.stopwatch != nil)
            if let stopwatch = model.stopwatch {
                StopwatchRow(stopwatch: stopwatch, snapshotDate: snapshotDate,
                             toggle: { model.toggleStopwatch() }, reset: { model.resetStopwatch() })
                    .frame(minHeight: rowHeight)
                    .overlay(alignment: .bottom) {
                        if split < model.visible.count { Divider().padding(.leading, 24) }
                    }
                jobRows(model.visible[split...], selectable: selectable)
            }
        }
        return VStack(spacing: 8) {
            if let group {
                HStack {
                    FlightTrack(ready: group.readyCount, total: group.members.count, tint: group.status.color)
                        .frame(height: 20)
                    if !group.isSettled && !group.agentStates.isEmpty {
                        SmallButton(model.groupAlertsOn ? "bell.fill" : "bell.slash",
                                    model.groupAlertsOn ? "Mute Group Finish Alert" : "Enable Group Finish Alert",
                                    action: model.toggleGroupAlerts)
                    }
                }
                if (group.status != .running && !group.isReady) || !model.agents.waiting.isEmpty {
                    Text("\(group.readyCount) of \(group.members.count) ready")
                        .font(.callout.monospacedDigit()).foregroundStyle(.second)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if rowCount > 0 && scrollAll {
                rows
            } else if rowCount > 0 {
                let ideal = CGFloat(min(5, rowCount)) * rowHeight
                ScrollView { rows }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(minHeight: rowHeight, idealHeight: ideal, maxHeight: ideal)
                    .layoutPriority(-1)
            }
            if group != nil {
                Button(action: model.dismissGroup) {
                    Text("Dismiss Group").frame(maxWidth: .infinity)
                }.buttonStyle(.bordered)
                    .help("Dismiss the group without stopping anything (⌘D)")
                    .accessibilityLabel("Dismiss Wait Group")
            } else if selectable {
                Button(action: model.waitForSelection) {
                    if count < 2 {
                        Text("Select at Least Two").frame(maxWidth: .infinity)
                    } else {
                        Label(count == model.selectable.count
                              ? (count == 2 ? "Wait for Both" : "Wait for All \(count)") : "Wait for \(count)",
                              systemImage: "link").frame(maxWidth: .infinity)
                    }
                }.buttonStyle(.borderedProminent).tint(.accentColor).disabled(count < 2)
                    .help("Wait for the selection (⌘Return)")
            }
            if !model.clearable.isEmpty {
                Button("Clear Finished") { model.dismiss(model.clearable) }
                    .buttonStyle(.link).font(.callout).help("Clear finished jobs (⌘K)")
            }
        }
    }
}

struct MusicWaveSheet: View {
    static let coverWarning = "May cover menu bar items next to the camera."
    @Environment(\.dismiss) private var dismiss
    var anySound = false
    let enable: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(anySound ? "Show Any Sound" : "Show Music Wave", systemImage: "waveform")
                .font(.headline)
            if anySound {
                Text("Arrive checks sound from every app, including calls and videos. It measures loudness only and saves nothing.")
                Text("Show Now Playing is a separate setting for titles and controls in other apps.")
                Text("This needs macOS audio access. If the music wave already has access, macOS may skip the prompt.")
                Text("macOS may show its recording indicator while Arrive measures sound. Without access, only supported music players can appear.")
                    .foregroundStyle(.second)
            } else if #available(macOS 14.2, *) {
                Text("Arrive needs audio access to measure the music player’s volume. It never records or saves sound.")
                Text("For YouTube and YouTube Music, the wave measures all Chrome audio, including other tabs.")
                Text("If you decline, the bars stay still.")
                    .foregroundStyle(.second)
            } else {
                Text("The bars stay still on this Mac. Sound reactions require macOS 14.2 or later.")
            }
            Text(Self.coverWarning).font(.callout)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(anySound ? "Show Any Sound" : "Show Wave") {
                    dismiss()
                    enable()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 360)
    }
}

private struct StopwatchRow: View {
    let stopwatch: StopwatchState
    let snapshotDate: Date?
    let toggle: () -> Void
    let reset: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            // Reuse the same aligned, transition-aware clock as timer rows.
            // A paused stopwatch always gets a static date.
            FlightRow(row: .stopwatch(stopwatch), detailed: true,
                      snapshotDate: stopwatch.isRunning ? snapshotDate : .now)
            control(stopwatch.isRunning ? "pause.circle.fill" : "play.circle.fill",
                    stopwatch.isRunning ? "Pause Stopwatch" : "Resume Stopwatch", action: toggle)
                .foregroundStyle(.orange)
            control("arrow.counterclockwise", "Reset Stopwatch", action: reset)
                .foregroundStyle(.second)
                .accessibilityHint("Removes the stopwatch")
        }
    }

    private func control(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.title3)
                .frame(width: 24, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label).help(label)
    }
}

private struct GroupChoice: View {
    @ObservedObject var model: HubModel
    let key: ActivityKey
    let title: String

    var body: some View {
        let chosen = !model.excluded.contains(key)
        Toggle("Wait for \(title)",
               isOn: Binding(get: { chosen }, set: { _ in model.toggleJob(key) }))
            .labelsHidden().toggleStyle(.checkbox)
            .accessibilityValue(chosen ? "Selected" : "Not selected")
            .help(chosen ? "Exclude from group" : "Include in group")
    }
}

private struct JobRow: View {
    @ObservedObject var model: HubModel
    let record: ActivityRecord
    let selectable: Bool
    let snapshotDate: Date?
    let close: () -> Void
    @State private var preview: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    private var job: Activity { record.activity }
    private var status: JobStatus { JobStatus(record) }

    var body: some View {
        HStack(spacing: 8) {
            let row = JobPresentation(record, model: model)
            Group {
                if row.showsBar && !typeSize.isAccessibilitySize { DownloadRow(row: row, now: snapshotDate ?? .now) }
                else { FlightRow(row: row, detailed: true, snapshotDate: snapshotDate) }
            }
                .frame(maxHeight: .infinity)
                .opens(row.opens.map { label in
                    SourceLink(label: label) {
                        if model.open(job.key) { close() } else { model.showNotice("That isn’t open any more.") }
                    }
                }, reach: CGSize(width: 5, height: -3))
            if row.inGroup, let group = model.store.group,
               !group.agentStates.isEmpty || group.members.count != model.visible.count {
                Image(systemName: "link").font(.footnote).foregroundStyle(.second)
                    .accessibilityHidden(true)
            }
            if row.canReveal {
                SmallButton("magnifyingglass", "Reveal \(model.displayName(job)) in Finder") {
                    model.reveal(job.key)
                }
            }
            if job.key.isClock && status == .running {
                SmallButton("xmark.circle.fill", "Cancel \(model.displayName(job))") {
                    model.cancelClock(job.key)
                }
                .foregroundStyle(.orange)
            }
            if status == .failed && job.key.terminalSource == .run {
                SmallButton("text.alignleft", "Show error details for \(model.displayName(job))") {
                    if let log = CapturedLog(key: job.key, model: model) {
                        preview = log.text
                    } else {
                        model.showNotice("No error log. Use run --capture-errors to save one.")
                    }
                }
                .popover(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
                    ScrollView {
                        Text(preview ?? "").font(.callout)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
                    }.frame(width: 208, height: 160)
                }
            }
            if selectable && status == .running {
                GroupChoice(model: model, key: job.key, title: model.displayName(job))
            } else if status != .running && !model.inGroup(job.key) {
                SmallButton("xmark.circle", "Dismiss \(model.displayName(job))") { model.dismiss([job.key]) }
            }
        }
    }
}

/// How the panel's header fits. Tests ask for it.
enum HeaderForm: Hashable {
    case named, gear, stacked

    struct Key: PreferenceKey {
        static let defaultValue: HeaderForm? = nil
        static func reduce(value: inout HeaderForm?, nextValue: () -> HeaderForm?) { value = value ?? nextValue() }
    }
}

private struct SmallButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    init(_ symbol: String, _ label: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.action = action
    }

    var body: some View {
        Button(label, systemImage: symbol, action: action)
            .labelStyle(.iconOnly).imageScale(.medium)
            .symbolRenderingMode(.hierarchical).buttonStyle(.borderless)
            .controlSize(.regular).help(label)
    }
}
