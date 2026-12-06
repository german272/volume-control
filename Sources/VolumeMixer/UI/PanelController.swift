import AppKit
import SwiftUI

final class MixerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// A floating, non-activating panel: it takes keyboard focus (Esc) without
/// pulling the user out of the app they're in.
final class PanelController: NSObject, NSWindowDelegate {
    enum Anchor { case screenCenter, statusItem(NSRect) }

    private let model: MixerModel
    private let panel: MixerPanel
    private let hosting: NSHostingController<AnyView>
    private var sizeObservation: NSKeyValueObservation?
    private var keyMonitor: Any?
    private var clickMonitor: Any?
    private var lastHide = Date.distantPast

    var onOpenSettings: (() -> Void)?
    var isVisible: Bool { panel.isVisible }

    init(model: MixerModel) {
        self.model = model
        panel = MixerPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 300),
                           styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                           backing: .buffered, defer: false)
        hosting = NSHostingController(rootView: AnyView(EmptyView()))
        super.init()

        hosting.rootView = AnyView(MixerView(model: model,
                                             openSettings: { [weak self] in self?.hide(); self?.onOpenSettings?() },
                                             close: { [weak self] in self?.hide() }))
        hosting.sizingOptions = [.preferredContentSize]

        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.contentViewController = hosting
        panel.delegate = self

        sizeObservation = hosting.observe(\.preferredContentSize, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.fitToContent() }
        }
    }

    func toggle(anchor: Anchor) {
        if panel.isVisible { hide(); return }
        // A click on the status item first closes the panel via the outside-click monitor;
        // don't immediately reopen it.
        if case .statusItem = anchor, Date().timeIntervalSince(lastHide) < 0.25 { return }
        show(anchor: anchor)
    }

    func show(anchor: Anchor) {
        model.panelVisible = true
        hosting.view.layoutSubtreeIfNeeded()
        let size = hosting.view.fittingSize
        panel.setContentSize(size)

        switch anchor {
        case .screenCenter:
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
            if let frame = screen?.visibleFrame {
                let top = frame.maxY - frame.height * 0.2
                panel.setFrameTopLeftPoint(NSPoint(x: frame.midX - size.width / 2, y: top))
            }
        case .statusItem(let rect):
            let screen = NSScreen.screens.first { NSMouseInRect(NSPoint(x: rect.midX, y: rect.midY), $0.frame, false) }
            var x = rect.midX - size.width / 2
            if let frame = screen?.visibleFrame {
                x = min(max(x, frame.minX + 8), frame.maxX - size.width - 8)
            }
            panel.setFrameTopLeftPoint(NSPoint(x: x, y: rect.minY - 6))
        }

        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 1
        }
        installMonitors()
    }

    func hide() {
        guard panel.isVisible else { return }
        removeMonitors()
        lastHide = Date()
        model.panelVisible = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.1
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, !self.model.panelVisible else { return }
            self.panel.orderOut(nil)
        })
    }

    private func fitToContent() {
        guard panel.isVisible else { return }
        let size = hosting.view.fittingSize
        guard abs(size.height - panel.frame.height) > 0.5 || abs(size.width - panel.frame.width) > 0.5 else { return }
        let top = panel.frame.maxY
        panel.setFrame(NSRect(x: panel.frame.minX, y: top - size.height, width: size.width, height: size.height),
                       display: true)
        panel.invalidateShadow()
    }

    private func installMonitors() {
        removeMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.hide(); return nil } // Esc
            return event
        }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.hide()
        }
    }

    private func removeMonitors() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        keyMonitor = nil
        clickMonitor = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        hide()
    }
}
