import AppKit
import SwiftUI

/// Buttons work on the first click even though the panel never becomes active.
private final class FirstClickView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let model = CardModel()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let toggle = NSMenuItem(title: "Hide card", action: #selector(toggleCard), keyEquivalent: "")
    private let panel = NSPanel(contentRect: .init(x: 0, y: 0, width: 400, height: 100),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = true
        panel.contentView = FirstClickView(rootView: CardView(model: model) { [weak self] in self?.resize($0) })

        let menu = NSMenu()
        toggle.target = self
        menu.delegate = self
        menu.items = [toggle, .separator(), NSMenuItem(title: "Quit T3 Approvals", action: #selector(NSApplication.terminate), keyEquivalent: "")]
        statusItem.menu = menu

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.bringBackOnScreen() }
        }
        track()
        Task { await model.run() }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let waiting = model.queue.current != nil || model.readError != nil
        toggle.title = !waiting ? "Nothing waiting" : model.hidden ? "Show card" : "Hide card"
        toggle.action = waiting ? #selector(toggleCard) : nil
    }

    @objc private func toggleCard() { model.hidden ? model.show() : model.hide() }

    /// Re-runs whenever the model values it reads change.
    private func track() {
        withObservationTracking {
            let count = model.queue.requests.count
            statusItem.button?.image = NSImage(systemSymbolName: count > 0 ? "hand.raised.fill" : "hand.raised",
                                               accessibilityDescription: "T3 Approvals, \(count) waiting")
            statusItem.button?.title = count > 0 ? " \(count)" : ""
            if model.isVisible {
                if !panel.isVisible { place(); panel.orderFrontRegardless() }
            } else {
                panel.orderOut(nil)
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
    }

    private func place() {
        guard let area = NSScreen.main?.visibleFrame else { return }
        panel.setFrameTopLeftPoint(NSPoint(x: area.maxX - panel.frame.width - 12, y: area.maxY - 12))
    }

    private func bringBackOnScreen() {
        if !NSScreen.screens.contains(where: { $0.visibleFrame.contains(panel.frame) }) { place() }
    }

    /// Grows downwards from the top right corner.
    private func resize(_ size: CGSize) {
        let old = panel.frame
        guard size.height > 0, size != old.size else { return }
        panel.setFrame(NSRect(x: old.maxX - size.width, y: old.maxY - size.height, width: size.width, height: size.height), display: true)
        panel.invalidateShadow()
    }
}
