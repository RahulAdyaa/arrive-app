import AppKit
import SwiftUI
import HubCore

/// Works in global AppKit coordinates, including secondary displays to the left.
struct NotchPlacement: Equatable {
    static let menuWidth: CGFloat = 360
    static let hoverSlop: CGFloat = 4
    /// Physical camera cutout, including fractional Retina edges.
    let frame: CGRect
    private(set) var platformWidth: CGFloat
    private(set) var windowFrame: CGRect

    /// The open shape for a layout. It is narrower with only music in it.
    func opened(for layout: NotchPeek.Layout?) -> Self {
        guard layout?.musicOnly == true else { return self }
        var copy = self
        copy.platformWidth = min(platformWidth, max(NotchPeek.musicWidth, frame.width + 100))
        return copy
    }

    static let dropDepth: CGFloat = 66

    /// The smaller shape for files, in a window with room for the spring.
    var dropArea: Self {
        var copy = self
        copy.platformWidth = min(platformWidth, frame.width + 130)
        let width = copy.platformWidth + 48, height = frame.height + Self.dropDepth + 28
        copy.windowFrame = CGRect(x: frame.midX - width / 2, y: frame.maxY - height, width: width, height: height)
        return copy
    }

    /// Only what can be seen takes a file. Around it, the window behind does.
    var dropShape: CGRect {
        let width = dropArea.platformWidth
        return CGRect(x: frame.midX - width / 2, y: frame.minY - Self.dropDepth,
                      width: width, height: frame.height + Self.dropDepth + 1)
    }

    func acceptsHover(at point: CGPoint) -> Bool {
        point.x >= frame.minX && point.x < frame.maxX &&
            point.y >= frame.minY - Self.hoverSlop && point.y <= frame.maxY
    }

    static let markExtension: CGFloat = 21

    func acceptsAgentMark(at point: CGPoint) -> Bool {
        point.x >= frame.maxX && point.x < frame.maxX + Self.markExtension &&
            point.y >= frame.minY - Self.hoverSlop && point.y <= frame.maxY
    }

    init?(display: NSRect, safeTop: CGFloat, left: NSRect?, right: NSRect?) {
        guard safeTop > 0, let left, let right,
              right.minX > left.maxX, left.maxX >= display.minX, right.minX <= display.maxX
        else { return nil }

        frame = CGRect(x: left.maxX, y: display.maxY - safeTop,
                       width: right.minX - left.maxX, height: safeTop)
        let available = 2 * min(frame.midX - display.minX, display.maxX - frame.midX)
        platformWidth = min(available - 24, max(NotchPeek.width, frame.width + 200))
        guard platformWidth >= frame.width + 100 else { return nil }
        // Leave room on every side for spring overshoot, never for hit testing.
        let width = ceil(min(available, max(platformWidth + 24, frame.width + NotchWings().width + 12)) / 2) * 2
        let height = ceil(safeTop + NotchPeek.maximumHeight + 16)
        windowFrame = CGRect(x: floor(frame.midX - width / 2), y: display.maxY - height,
                             width: width, height: height)
        guard display.contains(windowFrame) else { return nil }
    }

    init?(screen: NSScreen) {
        self.init(display: screen.frame, safeTop: screen.safeAreaInsets.top,
                  left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea)
    }

    /// False on an iMac or a desktop Mac, and on a MacBook that is closed.
    @MainActor static var isOnThisMac: Bool { NSScreen.screens.contains { Self(screen: $0) != nil } }

    static func panelFrame(size: CGSize, anchor: CGRect, display: CGRect) -> CGRect {
        // Use visibleFrame so the Dock on any edge and other system UI stay accessible.
        let left = ceil(display.minX + 8)
        let right = floor(display.maxX - 8)
        let bottom = ceil(display.minY + 8)
        let top = floor(min(display.maxY, anchor.minY) - 6)
        let width = min(size.width, max(0, right - left))
        let height = min(size.height, max(0, top - bottom))
        let x = min(max(left, (anchor.midX - width / 2).rounded()), right - width)
        return CGRect(x: x, y: top - height, width: width, height: height)
    }
}

final class FloatingPanel: NSPanel {
    #if DEBUG
    private(set) var setFrameCount = 0
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        setFrameCount += 1
        super.setFrame(frameRect, display: flag)
    }
    #endif
    private let allowsKeyboard: Bool
    /// Our panels are never the active window, and glass is dull there. macOS
    /// asks once, when the panel first shows, so this is set before that.
    var activeLook = false
    private static let ownLook: (@convention(c) (NSPanel, Selector) -> Bool)? = {
        class_getInstanceMethod(NSPanel.self, Selector(("_hasActiveAppearance"))).map {
            unsafeBitCast(method_getImplementation($0), to: (@convention(c) (NSPanel, Selector) -> Bool).self)
        }
    }()
    /// A private question of AppKit's. If it ever goes away, nobody asks this
    /// and the glass only falls back to its dull look.
    @objc(_hasActiveAppearance) func hasActiveLook() -> Bool {
        activeLook || (Self.ownLook?(self, Selector(("_hasActiveAppearance"))) ?? isKeyWindow)
    }
    override var canBecomeKey: Bool { allowsKeyboard }
    override var canBecomeMain: Bool { false }
    var cancel: (() -> Void)?
    var command: ((String) -> Bool)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, !event.isARepeat,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
           let input = event.charactersIgnoringModifiers, command?(input) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func cancelOperation(_ sender: Any?) { cancel?() }

    init(shadow: Bool, allowsKeyboard: Bool = false) {
        self.allowsKeyboard = allowsKeyboard
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = shadow
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + (shadow ? 2 : 1))
    }
}

@MainActor
final class MenuBarPresenter: NSObject {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var onClick: ((NSRect, NSScreen) -> Void)?
    var onAlternateClick: (() -> Void)?
    private var last: Summary?
    private var iconOnly = false

    override init() {
        super.init()
        item.button?.target = self
        item.button?.action = #selector(pressed)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.imagePosition = .imageLeading
        item.button?.cell?.usesSingleLineMode = true
        item.button?.cell?.wraps = false
        item.button?.imageScaling = .scaleProportionallyDown
        item.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .semibold)
        item.button?.setAccessibilityLabel("Arrive")
    }

    @objc func pressed() {
        if NSApp.currentEvent?.type == .rightMouseUp { onAlternateClick?(); return }
        if let (rect, screen) = location { onClick?(rect, screen) }
    }

    // A crowded or hidden menu bar can temporarily have no status-item window.
    // Opening the app from Spotlight must still give a keyboard user a panel.
    var location: (NSRect, NSScreen)? {
        let window = item.button?.window
        guard let screen = window?.screen ?? NSScreen.main ?? NSScreen.screens.first else { return nil }
        if let rect = window?.frame, screen.frame.intersects(rect), rect.minY > screen.frame.midY {
            return (rect, screen)
        }
        let top = min(screen.visibleFrame.maxY, screen.frame.maxY - screen.safeAreaInsets.top)
        return (NSRect(x: screen.visibleFrame.maxX - 40, y: top, width: 32, height: 1), screen)
    }

    func refresh(_ summary: Summary, notchEnabled: Bool = true, screens: [NSScreen] = NSScreen.screens) {
        // The notch can time out after a job ends. Keep the menu item steady
        // until the display or the user's chosen presentation changes.
        let compact = notchEnabled && screens.contains { NotchPlacement(screen: $0) != nil }
        if summary == last, compact == iconOnly { return }
        last = summary
        iconOnly = compact
        let symbol: String
        switch summary.status {
        case .failed: symbol = "xmark.octagon.fill"
        case .lost: symbol = "questionmark.circle"
        case .cancelled: symbol = "minus.circle"
        case .succeeded: symbol = "checkmark.circle.fill"
        default: symbol = summary.waitingCount > 0 ? "exclamationmark.circle.fill" : "paperplane.fill"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Arrive")
        image?.isTemplate = true
        item.button?.image = image
        item.button?.title = compact ? "" : summary.count
        item.button?.toolTip = "Arrive · \(summary.label)"
        item.button?.setAccessibilityValue(summary.label)
    }
}
