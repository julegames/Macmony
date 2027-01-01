import AppKit
import Combine

/// Covers the whole screen, including the strips beside the notch. macOS keeps
/// those black in its own full screen, so this is a borderless opaque window
/// hosting the single MetalScreenView directly (no NSHostingView, no overlay
/// sibling) to unlock macOS Direct-to-Display hardware scanout at 120 Hz.
final class FullDisplay: NSWindow {
    private var leave: () -> Void = {}
    private var observer: NSObjectProtocol?
    private weak var session: Session?
    private var panel: DesktopPanel.Panel?
    private var cancellables = Set<AnyCancellable>()
    private var waitingOverlay: NSView?
    private var waitingLabel: NSTextField?

    static func fits(_ screen: NSScreen?) -> Bool { (screen?.safeAreaInsets.top ?? 0) > 0 }

    convenience init(on screen: NSScreen, session: Session, leave: @escaping () -> Void) {
        self.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        self.leave = leave
        self.session = session

        isReleasedWhenClosed = false
        backgroundColor = .black
        isOpaque = true
        hasShadow = false
        isMovable = false
        collectionBehavior = [.managed, .fullScreenNone]
        title = "Macmony"

        let panel = DesktopPanel.Panel(frame: NSRect(origin: .zero, size: screen.frame.size))
        panel.autoresizingMask = [.width, .height]
        panel.session = session
        panel.attach(feed: session.feed)
        panel.onVsyncPhase = { [weak session] phaseNs, periodNs in
            session?.inputChannel.sendVsyncPhase(
                phaseNs: UInt32(min(phaseNs, UInt64(UInt32.max))),
                periodNs: UInt32(min(periodNs, UInt64(UInt32.max)))
            )
        }
        self.panel = panel
        contentView = panel
        setFrame(screen.frame, display: true)

        bind(session: session)

        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, let now = self.screen ?? NSScreen.main else { return }
            self.setFrame(now.frame, display: true)
        }
    }

    private func bind(session: Session) {
        let syncMouse: () -> Void = { [weak self, weak session] in
            guard let self, let session, let panel = self.panel else { return }
            panel.useMouse = session.mouseAvailable && session.desktopReady && !session.waitingForDisplay && session.acceptsInput
            self.updateWaitingOverlay(show: session.waitingForDisplay, status: session.status)
        }

        session.$mouseAvailable.dropFirst().receive(on: RunLoop.main).sink { _ in syncMouse() }.store(in: &cancellables)
        session.$desktopReady.dropFirst().receive(on: RunLoop.main).sink { _ in syncMouse() }.store(in: &cancellables)
        session.$waitingForDisplay.dropFirst().receive(on: RunLoop.main).sink { _ in syncMouse() }.store(in: &cancellables)
        session.$controlsReady.dropFirst().receive(on: RunLoop.main).sink { _ in syncMouse() }.store(in: &cancellables)
        session.$guestKeys.dropFirst().receive(on: RunLoop.main).sink { _ in syncMouse() }.store(in: &cancellables)
        session.$action.dropFirst().receive(on: RunLoop.main).sink { _ in syncMouse() }.store(in: &cancellables)
        session.$status.dropFirst().receive(on: RunLoop.main).sink { [weak self] status in
            self?.waitingLabel?.stringValue = status
        }.store(in: &cancellables)

        syncMouse()
    }

    private func updateWaitingOverlay(show: Bool, status: String) {
        if !show {
            // Remove overlay completely so MetalScreenView has zero subviews and
            // qualifies for WindowServer Direct-to-Display scanout.
            waitingOverlay?.removeFromSuperview()
            waitingOverlay = nil
            waitingLabel = nil
            return
        }
        guard let panel else { return }
        if let label = waitingLabel {
            label.stringValue = status
            return
        }

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.startAnimation(nil)

        let label = NSTextField(labelWithString: status)
        label.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        label.textColor = .white
        label.alignment = .center
        waitingLabel = label

        let stopButton = NSButton(title: L("停止"), target: self, action: #selector(stopVM))
        stopButton.bezelStyle = .rounded
        stopButton.appearance = NSAppearance(named: .darkAqua)

        let stack = NSStackView(views: [spinner, label, stopButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        panel.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: panel.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
        ])
        waitingOverlay = stack
    }

    @objc private func stopVM() {
        session?.stop()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }

    // The menu's "Exit Full Screen" and its shortcut.
    override func toggleFullScreen(_ sender: Any?) { leave() }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(toggleFullScreen(_:)) || super.validateUserInterfaceItem(item)
    }

    func open() {
        NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
        makeKeyAndOrderFront(nil)
        if let panel {
            makeFirstResponder(panel)
            session?.fullScreenCursorChanged = { [weak panel] in panel?.shape() }
        }
        if let session, let panel {
            panel.useMouse = session.mouseAvailable && session.desktopReady && !session.waitingForDisplay && session.acceptsInput
            updateWaitingOverlay(show: session.waitingForDisplay, status: session.status)
            panel.shape()
        }
    }

    func finish() {
        cancellables.removeAll()
        session?.fullScreenCursorChanged = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        waitingOverlay?.removeFromSuperview()
        waitingOverlay = nil
        waitingLabel = nil
        if let panel {
            panel.releaseHeld()
            panel.detachFeed()
            panel.onVsyncPhase = nil
        }
        panel = nil
        NSApp.presentationOptions = []
        orderOut(nil)
        contentView = nil
    }
}
