import AppKit
import SwiftUI

class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

class TerminalPanel: NSPanel {
    private let sessionStore: SessionStore
    private static let collapsedHeight: CGFloat = 44
    private var expandedHeight: CGFloat = 160

    private static let widthKey = "panelWidth"
    private static let heightKey = "panelExpandedHeight"
    private static let defaultWidth: CGFloat = 480
    private static let defaultHeight: CGFloat = 160
    private static let minWidth: CGFloat = 320
    private static let minHeight: CGFloat = 100
    private static let maxWidth: CGFloat = 900
    private static let maxHeight: CGFloat = 720

    private static func sanitize(_ value: Double, min: CGFloat, max: CGFloat, fallback: CGFloat) -> CGFloat {
        let v = CGFloat(value)
        guard v >= min else { return fallback }
        return Swift.min(v, max)
    }

    init(sessionStore: SessionStore) {
        self.sessionStore = sessionStore

        // Restore the user's previously-adjusted size, clamping to sane bounds.
        // A window manager keystroke or runaway resize could otherwise persist
        // a screen-sized value that makes the panel reappear gigantic.
        let savedWidth = UserDefaults.standard.double(forKey: Self.widthKey)
        let savedHeight = UserDefaults.standard.double(forKey: Self.heightKey)
        let initialWidth = Self.sanitize(savedWidth, min: Self.minWidth, max: Self.maxWidth, fallback: Self.defaultWidth)
        let initialHeight = Self.sanitize(savedHeight, min: Self.minHeight, max: Self.maxHeight, fallback: Self.defaultHeight)

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: initialWidth, height: initialHeight),
            styleMask: [.borderless, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        self.expandedHeight = initialHeight

        isFloatingPanel = true
        level = .floating
        isMovableByWindowBackground = false
        backgroundColor = .clear
        hasShadow = true
        isOpaque = false
        animationBehavior = .none
        hidesOnDeactivate = false
        minSize = NSSize(width: Self.minWidth, height: Self.minHeight)
        maxSize = NSSize(width: Self.maxWidth, height: Self.maxHeight)

        let contentView = PanelContentView(
            sessionStore: sessionStore,
            onClose: { [weak self] in self?.hidePanel() },
            onToggleExpand: { [weak self] in self?.handleToggleExpand() }
        )
        let hosting = ClickThroughHostingView(rootView: contentView)
        // Don't let SwiftUI's intrinsic content size dictate the window frame.
        // When session status icons change (e.g. spinner → checkmark), the
        // SwiftUI tree's intrinsic width can change; without this, that change
        // can propagate up and clobber the user's resized width.
        hosting.sizingOptions = []
        self.contentView = hosting

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidResignKey),
            name: NSWindow.didResignKeyNotification,
            object: self
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: self
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHidePanel),
            name: .NotchyHidePanel,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExpandPanel),
            name: .NotchyExpandPanel,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowDidResize),
            name: NSWindow.didResizeNotification,
            object: self
        )
    }

    @objc private func handleWindowDidResize(_ notification: Notification) {
        NSLog("[Notchy] didResize  frame=\(frame.size) inLiveResize=\(inLiveResize)")
        guard inLiveResize else { return }
        let clampedWidth = min(max(frame.width, Self.minWidth), Self.maxWidth)
        UserDefaults.standard.set(Double(clampedWidth), forKey: Self.widthKey)
        if sessionStore.isTerminalExpanded {
            let clampedHeight = min(max(frame.height, Self.minHeight), Self.maxHeight)
            expandedHeight = clampedHeight
            UserDefaults.standard.set(Double(clampedHeight), forKey: Self.heightKey)
        }
    }

    private func clampWidth(_ rect: NSRect) -> NSRect {
        guard !inLiveResize else { return rect }
        var clamped = rect
        clamped.size.width = frame.width
        return clamped
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        if frameRect.width != frame.width {
            NSLog("[Notchy] setFrame  \(frame.size) -> \(frameRect.size) inLiveResize=\(inLiveResize) stack=\(Thread.callStackSymbols.prefix(8).joined(separator: " | "))")
        }
        super.setFrame(clampWidth(frameRect), display: flag)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool, animate animateFlag: Bool) {
        if frameRect.width != frame.width {
            NSLog("[Notchy] setFrame:animate  \(frame.size) -> \(frameRect.size) inLiveResize=\(inLiveResize) stack=\(Thread.callStackSymbols.prefix(8).joined(separator: " | "))")
        }
        super.setFrame(clampWidth(frameRect), display: flag, animate: animateFlag)
    }

    override func setContentSize(_ size: NSSize) {
        if size.width != frame.size.width {
            NSLog("[Notchy] setContentSize  \(frame.size) -> \(size) inLiveResize=\(inLiveResize) stack=\(Thread.callStackSymbols.prefix(8).joined(separator: " | "))")
        }
        super.setContentSize(size)
    }

    func showPanel(below rect: NSRect) {
        if let screen = NSScreen.main {
            let panelWidth = frame.width
            let panelHeight = frame.height
            let x = rect.midX - panelWidth / 2
            let y = screen.visibleFrame.maxY - panelHeight
            setFrameOrigin(NSPoint(x: x, y: y))
        }
        makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
    }

    func showPanelCentered(on screen: NSScreen) {
        let screenFrame = screen.frame
        let panelWidth = frame.width
        let panelHeight = frame.height
        let x = screenFrame.midX - panelWidth / 2
        let y = screenFrame.maxY - panelHeight
        setFrameOrigin(NSPoint(x: x, y: y))
        makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
    }

    func hidePanel() {
        orderOut(nil)
    }

    private func handleToggleExpand() {
        updateOpacity()
        if sessionStore.isTerminalExpanded {
            let newHeight = expandedHeight
            var newFrame = frame
            newFrame.origin.y -= (newHeight - frame.height)
            newFrame.size.height = newHeight
            minSize = NSSize(width: 320, height: 100)
            setFrame(newFrame, display: true, animate: false)
        } else {
            expandedHeight = frame.height
            let newHeight = Self.collapsedHeight
            var newFrame = frame
            newFrame.origin.y += (frame.height - newHeight)
            newFrame.size.height = newHeight
            minSize = NSSize(width: 320, height: Self.collapsedHeight)
            setFrame(newFrame, display: true, animate: false)
        }
    }

    @objc private func handleHidePanel() {
        hidePanel()
    }

    @objc private func handleExpandPanel() {
        handleToggleExpand()
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        updateOpacity()
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        if !sessionStore.isPinned && !sessionStore.isShowingDialog && attachedSheet == nil && childWindows?.isEmpty ?? true {
            hidePanel()
        }
        updateOpacity()
    }

    private func updateOpacity() {
        let collapsed = !sessionStore.isTerminalExpanded
        let unfocused = !isKeyWindow
        alphaValue = (collapsed && unfocused) ? 0.8 : 1.0
        backgroundColor = .clear
    }

    override func sendEvent(_ event: NSEvent) {
        let wasKey = isKeyWindow
        super.sendEvent(event)
        if !wasKey && event.type == .leftMouseDown {
            super.sendEvent(event)
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
