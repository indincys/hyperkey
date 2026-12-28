import Cocoa
import SwiftUI

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static let frameAutosaveName: NSWindow.FrameAutosaveName = "HyperSettingsWindow"

    private let model: SettingsModel
    private var onClose: ((SettingsWindowController) -> Void)?
    private var hasShown = false
    private(set) var isClosing = false

    init(delegate: AppDelegate, onClose: ((SettingsWindowController) -> Void)? = nil) {
        model = SettingsModel(delegate: delegate)
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: true
        )
        window.title = "Hyper 设置"
        // Lifecycle is managed explicitly via `windowWillClose` and `onClose`.
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: SettingsView(model: model))
        window.center()
        window.setFrameAutosaveName(Self.frameAutosaveName)

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    func show() {
        guard !isClosing else { return }
        if hasShown {
            model.reload()
        } else {
            hasShown = true
        }
        // An accessory app has no Dock icon, so it has to ask for activation explicitly
        // or the window opens behind whatever the user was using.
        NSApp.activate(ignoringOtherApps: true)
        // A miniaturised window is the same dead end as no window at all — there is no Dock
        // icon to click and no menu bar item to point at when the status item is hidden,
        // and `makeKeyAndOrderFront` leaves a minimised window minimised.
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }

    /// The config file changed underneath us (hand edit, or the menu bar toggle).
    func configDidChangeExternally() {
        guard !isClosing, window?.isVisible == true else { return }
        model.reload()
    }

    /// Permission or tap state changed; flips the onboarding screen over to the real
    /// settings the moment access is granted.
    func refreshStatus(trusted: Bool? = nil, tapRunning: Bool? = nil) {
        guard !isClosing, window?.isVisible == true else { return }
        model.refreshStatus(trusted: trusted, tapRunning: tapRunning)
    }

    func windowWillClose(_ notification: Notification) {
        // Persist window placement immediately, then defer detaching the SwiftUI hosting
        // hierarchy and releasing the controller to the next main-loop turn so AppKit does
        // not observe synchronous self-deallocation mid-notification dispatch. Any active F18
        // recording window is still reverted cleanly on schedule by `HIDRemapper`'s own timer.
        isClosing = true
        window?.saveFrame(usingName: Self.frameAutosaveName)
        window?.delegate = nil
        let closingWindow = window
        let callback = onClose
        onClose = nil
        DispatchQueue.main.async {
            closingWindow?.contentViewController = nil
            callback?(self)
        }
    }
}
