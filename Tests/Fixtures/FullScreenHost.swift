// A separate foreground application for the opt-in full-screen check. It owns
// only its own window and exits even if the observer stops responding.
import AppKit

@MainActor
final class FullScreenHost: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let folder = URL(fileURLWithPath: CommandLine.arguments[1])
    private var window: NSWindow?
    private let previous = NSWorkspace.shared.frontmostApplication
    private let editor = NSTextView()
    private var typing = false
    private var sent = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let screen = NSScreen.screens.first(where: { $0.auxiliaryTopLeftArea != nil }) else {
            NSApp.terminate(nil)
            return
        }
        let frame = CGRect(x: screen.frame.midX - 260, y: screen.frame.midY - 100, width: 520, height: 200)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable, .closable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.title = "Arrive"
        window.delegate = self
        window.backgroundColor = NSColor(white: 0.08, alpha: 1)
        let label = NSTextField(labelWithString: "Checking full-screen hover…")
        label.font = .systemFont(ofSize: 18, weight: .medium)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        if let content = window.contentView {
            content.addSubview(label)
            editor.isRichText = false
            editor.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
            editor.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(editor)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: -20),
                editor.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                editor.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 12),
                editor.widthAnchor.constraint(equalToConstant: 400),
                editor.heightAnchor.constraint(equalToConstant: 32)
            ])
        }
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { window.toggleFullScreen(nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) { NSApp.terminate(nil) }
    }

    // Keep events within this process. Never reactivate the editor during the
    // probe. If the foreground window loses focus the counter stops advancing.
    private func typeNext() {
        guard typing, let window, NSApp.isActive, window.isKeyWindow,
              window.firstResponder === editor else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "a",
                charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0) else { return }
            NSApp.sendEvent(event)
        }
        sent += 1
        guard editor.string == String(repeating: "a", count: sent) else { return }
        try? Data(String(sent).utf8).write(to: folder.appendingPathComponent("typed"), options: .atomic)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.075) { [weak self] in self?.typeNext() }
    }

    func windowDidResignKey(_ notification: Notification) { typing = false }

    func windowDidEnterFullScreen(_ notification: Notification) {
        window?.makeFirstResponder(editor)
        typing = true
        typeNext()
        try? Data().write(to: folder.appendingPathComponent("entered"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.typing = false
            self?.window?.toggleFullScreen(nil)
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        try? Data().write(to: folder.appendingPathComponent("exited"))
        if NSApp.isActive { previous?.activate() }
        NSApp.terminate(nil)
    }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = FullScreenHost()
    app.setActivationPolicy(.regular)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
