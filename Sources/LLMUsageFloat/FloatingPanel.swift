import AppKit
import SwiftUI

/// Borderless, click-through-free translucent panel. Level and Spaces behavior follow `WindowMode`.
final class FloatingPanel: NSPanel {
    private static let autosaveName = "LLMUsageFloat.Panel"

    /// Level of the pinned desktop mode: just above the Finder desktop icons,
    /// below every normal window.
    private static var desktopLevel: NSWindow.Level {
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    }

    /// The display mode last passed to `apply(mode:)`.
    private var mode: WindowMode = .desktop
    /// Desktop mode only: the panel was clicked and temporarily sits at the normal level.
    private(set) var isRaised = false
    /// True from the mouse-down that raised the panel until a tap handler consumes it.
    private var raisedByCurrentClick = false
    /// Token of the global mouse-down monitor installed in `init`.
    private var globalClickMonitor: Any?

    init<Content: View>(rootView: Content, mode: WindowMode) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 240),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        // Must run after `isFloatingPanel = true`, which sets the level to .floating.
        apply(mode: mode)
        isOpaque = false
        backgroundColor = .clear
        // Dragging is driven explicitly by the SwiftUI content (see below).
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .utilityWindow
        isReleasedWhenClosed = false

        // NSHostingController resizes the window to the SwiftUI content's ideal size.
        let controller = NSHostingController(rootView: rootView)
        contentViewController = controller

        setFrameAutosaveName(Self.autosaveName)
        if !setFrameUsingName(Self.autosaveName) {
            placeInTopRightCorner()
        }

        // Desktop mode: a click in another app, or switching to another app,
        // sends a raised panel back to the desktop. Global monitors only see
        // events delivered to OTHER applications, so clicks on this panel or on
        // this app's own menus never trigger it.
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            self?.lowerToDesktop()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(otherAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
    }

    deinit {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Applies the window level, Spaces behavior and shadow for the given display mode.
    func apply(mode: WindowMode) {
        self.mode = mode
        isRaised = false
        switch mode {
        case .desktop:
            level = Self.desktopLevel
            collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            hasShadow = false
        case .normal:
            level = .normal
            collectionBehavior = [.canJoinAllSpaces, .stationary]
            hasShadow = true
        case .floating:
            level = .floating
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            hasShadow = true
        }
        invalidateShadow()
    }

    // MARK: Desktop mode: raise on click, lower on outside click
    //
    // In `.desktop` mode the panel sits below every normal window. A click on it
    // raises it to the normal level like any other window; a click in another
    // app (global monitor) or switching to another app puts it back on the
    // desktop. The other modes never raise or lower.

    /// Raises the panel from the desktop level. Returns false when nothing
    /// changed (not in desktop mode, or already raised).
    private func raiseFromDesktop() -> Bool {
        guard mode == .desktop, !isRaised else { return false }
        level = .normal
        hasShadow = true
        invalidateShadow()
        orderFrontRegardless()
        isRaised = true
        return true
    }

    /// Sends a raised panel back to the desktop level. No-op in the other modes
    /// or when the panel is not raised.
    func lowerToDesktop() {
        guard mode == .desktop, isRaised else { return }
        isRaised = false
        level = Self.desktopLevel
        hasShadow = false
        invalidateShadow()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            raisedByCurrentClick = raiseFromDesktop()
        }
        // Always deliver the click: a drag that starts with this mouse-down must keep working.
        super.sendEvent(event)
    }

    /// Returns whether the mouse-down being handled raised the panel, and resets
    /// the flag. Tap handlers call this so the click that only brings the panel
    /// forward does not also act on the content (as with any background window).
    func consumeRaiseClick() -> Bool {
        let raised = raisedByCurrentClick
        raisedByCurrentClick = false
        return raised
    }

    @objc private func otherAppActivated(_ note: Notification) {
        let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if activated?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lowerToDesktop()
        }
    }

    private func placeInTopRightCorner() {
        snap(to: .topRight)
    }

    /// Moves the panel to a screen corner (used from the menus, handy when the
    /// panel sits on the desktop and cannot be reached with the mouse).
    func snap(to corner: PanelCorner) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let margin: CGFloat = 24
        let x = corner.isLeft ? visible.minX + margin : visible.maxX - frame.width - margin
        let y = corner.isTop ? visible.maxY - frame.height - margin : visible.minY + margin
        setFrameOrigin(NSPoint(x: x, y: y))
        saveFrame(usingName: Self.autosaveName)
    }

    // MARK: Manual dragging
    //
    // `isMovableByWindowBackground` does not work reliably once the content is a
    // SwiftUI hierarchy with buttons and a context menu, so the view drives the
    // move explicitly: `beginDrag()` at the first drag event, `continueDrag()`
    // on every change, `endDrag()` to persist the frame.

    private var dragStartMouse: NSPoint?
    private var dragStartOrigin: NSPoint?

    /// - Parameter translationSoFar: the gesture's translation at recognition
    ///   time (SwiftUI, y down). Subtracting it recovers the exact mouse-down
    ///   point, so the window tracks the cursor 1:1 instead of lagging by the
    ///   recognition threshold.
    func beginDrag(translationSoFar: CGSize = .zero) {
        let mouse = NSEvent.mouseLocation
        dragStartMouse = NSPoint(x: mouse.x - translationSoFar.width, y: mouse.y + translationSoFar.height)
        dragStartOrigin = frame.origin
    }

    func continueDrag() {
        guard let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else {
            beginDrag()
            return
        }
        let now = NSEvent.mouseLocation
        setFrameOrigin(NSPoint(x: startOrigin.x + (now.x - startMouse.x), y: startOrigin.y + (now.y - startMouse.y)))
    }

    func endDrag() {
        dragStartMouse = nil
        dragStartOrigin = nil
        saveFrame(usingName: Self.autosaveName)
    }

    /// The panel instance owned by the app (there is only one).
    static var current: FloatingPanel? {
        NSApp.windows.lazy.compactMap { $0 as? FloatingPanel }.first
    }
}

enum PanelCorner: String, CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight

    var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    var isTop: Bool { self == .topLeft || self == .topRight }

    var label: String {
        switch self {
        case .topLeft: return "左上"
        case .topRight: return "右上"
        case .bottomLeft: return "左下"
        case .bottomRight: return "右下"
        }
    }
}
