import AppKit

if let result = Uninstall.run(CommandLine.arguments) ?? Updates.run(CommandLine.arguments) { exit(result) }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = ArriveDelegate()
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
