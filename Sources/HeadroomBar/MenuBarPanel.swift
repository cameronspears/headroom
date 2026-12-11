import AppKit
import Observation
import SwiftUI

/// Drives the fluid warp animation and live geometry between AppKit's `NSPanel` and SwiftUI's `Panel`.
@MainActor @Observable
final class PanelPresentation {
    /// True while the panel is expanded below the toolbar; false while tucked into the status item.
    var isPresented = false
    /// Normalized horizontal anchor (0...1) along the panel's top edge, directly beneath the menu bar button.
    var anchorX: CGFloat = 0.5
}

/// Borderless, transparent, non-activating floating panel that owns its own Spears System corners and shadow.
final class MenuBarPanelWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        isMovable = false
        hidesOnDeactivate = false
        isFloatingPanel = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }
}

/// Hosting view whose transparent shadow gutter passes clicks through so clicking just outside the card dismisses it.
final class PanelHostingView<Content: View>: NSHostingView<Content> {
    var shadowSide: CGFloat = 0
    var shadowBottom: CGFloat = 0
    var topGap: CGFloat = 0

    override func hitTest(_ point: NSPoint) -> NSView? {
        let cardRect = NSRect(
            x: shadowSide,
            y: shadowBottom,
            width: max(0, bounds.width - shadowSide * 2),
            height: max(0, bounds.height - topGap - shadowBottom)
        )
        guard cardRect.contains(point) else { return nil }
        return super.hitTest(point)
    }
}

/// Owns the menu bar item, the floating panel, and the Settings window.
/// Replaces SwiftUI's `MenuBarExtra(.window)` so:
/// 1. The outer window uses Spears System's exact 14px `superellipse(2)` squircle corners.
/// 2. The top edge is mathematically locked to the menu bar's bottom edge — it can never drift down.
/// 3. Opening and closing warp fluidly out of and back into the menu bar button.
@MainActor
final class MenuBarController: NSObject, NSWindowDelegate {
    static let cardWidth: CGFloat = 368
    static let topGap: CGFloat = Theme.Space.s1 // 4px intentional breathing room below the menu bar
    static let shadowSide: CGFloat = 24
    static let shadowBottom: CGFloat = 28
    static let panelWidth: CGFloat = cardWidth + shadowSide * 2

    private enum Stage: Equatable {
        case closed
        case opening
        case open
        case closing(generation: Int)
    }

    private let model: Model
    private let presentation = PanelPresentation()
    private var statusItem: NSStatusItem?
    private var panel: MenuBarPanelWindow?
    private var hostingView: PanelHostingView<MenuBarShell>?
    private var settingsWindow: NSWindow?

    private var stage: Stage = .closed
    private var closeGeneration = 0
    private var currentCardHeight: CGFloat = 360
    private var anchorMenuBarBottomY: CGFloat = 0
    private var panelMinX: CGFloat = 0

    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?

    init(model: Model) {
        self.model = model
        super.init()
    }

    func start() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.target = self
            button.action = #selector(toggleFromStatusItem(_:))
            button.sendAction(on: [.leftMouseDown])
        }
        statusItem = item
        observeMenuLabel()
        buildPanel()
    }

    private func observeMenuLabel() {
        let label = withObservationTracking {
            model.menuLabel
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeMenuLabel()
            }
        }
        applyMenuLabel(label)
    }

    private func applyMenuLabel(_ label: MenuLabel) {
        guard let button = statusItem?.button else { return }
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let image = NSImage(systemSymbolName: label.health.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        button.image = image
        button.title = label.free.isEmpty ? "" : " \(label.free)"
        button.setAccessibilityLabel("\(label.health.word), \(label.free) free")
        button.toolTip = "Headroom — \(label.health.word)"
    }

    private func buildPanel() {
        let shell = MenuBarShell(
            model: model,
            presentation: presentation,
            topGap: Self.topGap,
            shadowSide: Self.shadowSide,
            shadowBottom: Self.shadowBottom,
            onHeightChange: { [weak self] height in
                self?.handleContentHeightChange(height)
            },
            onOpenSettings: { [weak self] in
                self?.openSettings()
            }
        )
        let host = PanelHostingView(rootView: shell)
        host.shadowSide = Self.shadowSide
        host.shadowBottom = Self.shadowBottom
        host.topGap = Self.topGap

        let win = MenuBarPanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: currentCardHeight + Self.topGap + Self.shadowBottom)
        )
        win.contentView = host
        win.delegate = self

        self.hostingView = host
        self.panel = win
    }

    @objc private func toggleFromStatusItem(_ sender: AnyObject?) {
        switch stage {
        case .closed, .closing:
            openPanel()
        case .opening, .open:
            closePanel()
        }
    }

    func openPanel() {
        guard let panel, let hostingView else { return }
        closeGeneration += 1
        stage = .opening
        model.popoverOpen = true

        // Settle initial layout height before the first visible frame so the panel never jumps on open.
        if currentCardHeight < 120 {
            hostingView.layoutSubtreeIfNeeded()
            let fit = hostingView.fittingSize.height - Self.topGap - Self.shadowBottom
            if fit > 100 { currentCardHeight = fit }
        }

        recomputeAnchorFromStatusItem()
        applyPinnedFrame(cardHeight: currentCardHeight)

        statusItem?.button?.highlight(true)

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            presentation.isPresented = true
            panel.makeKeyAndOrderFront(nil)
            stage = .open
        } else {
            // If we were fully closed, start tucked into the toolbar; if reversing mid-close, spring straight back.
            if !panel.isVisible {
                presentation.isPresented = false
                panel.makeKeyAndOrderFront(nil)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.stage == .opening else { return }
                    self.presentation.isPresented = true
                    self.stage = .open
                }
            } else {
                panel.makeKeyAndOrderFront(nil)
                presentation.isPresented = true
                stage = .open
            }
        }

        installDismissMonitors()
    }

    func closePanel() {
        switch stage {
        case .closed, .closing: return
        case .opening, .open: performClose()
        }
    }

    private func performClose() {
        guard let panel, stage != .closed else { return }
        closeGeneration += 1
        let gen = closeGeneration
        stage = .closing(generation: gen)

        statusItem?.button?.highlight(false)
        removeDismissMonitors()
        model.popoverOpen = false
        presentation.isPresented = false

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let delay: TimeInterval = reduceMotion ? 0.01 : 0.19
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.stage == .closing(generation: gen) else { return }
            panel.orderOut(nil)
            self.stage = .closed
        }
    }

    /// Computes exact top-edge lock and horizontal alignment directly from the live menu bar button.
    private func recomputeAnchorFromStatusItem() {
        guard let button = statusItem?.button, let buttonWindow = button.window else { return }
        let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = buttonWindow.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        // Lock the panel's top edge to the bottom of the menu bar.
        anchorMenuBarBottomY = min(buttonRect.minY, visible.maxY)

        // Center the visible card beneath the status item, clamped inside the screen's horizontal bounds.
        let margin: CGFloat = 8
        let idealCardX = buttonRect.midX - Self.cardWidth / 2
        let clampedCardX = min(max(idealCardX, visible.minX + margin), visible.maxX - margin - Self.cardWidth)
        panelMinX = clampedCardX - Self.shadowSide

        // Normalized horizontal point on the card's top edge directly below the toolbar icon.
        let rawAnchor = (buttonRect.midX - clampedCardX) / Self.cardWidth
        presentation.anchorX = min(max(rawAnchor, 0.12), 0.88)
    }

    /// Resizes the panel while keeping its top edge (`maxY`) mathematically invariant at `anchorMenuBarBottomY`.
    private func applyPinnedFrame(cardHeight: CGFloat) {
        guard let panel else { return }
        let clampedCardHeight = max(120, ceil(cardHeight))
        let totalHeight = clampedCardHeight + Self.topGap + Self.shadowBottom
        let originY = anchorMenuBarBottomY - totalHeight
        let target = NSRect(x: panelMinX, y: originY, width: Self.panelWidth, height: totalHeight)
        if abs(panel.frame.origin.x - target.origin.x) > 0.5
            || abs(panel.frame.origin.y - target.origin.y) > 0.5
            || abs(panel.frame.size.width - target.size.width) > 0.5
            || abs(panel.frame.size.height - target.size.height) > 0.5 {
            panel.setFrame(target, display: true, animate: false)
        }
    }

    private func handleContentHeightChange(_ newHeight: CGFloat) {
        guard newHeight > 60, abs(newHeight - currentCardHeight) > 0.5 else { return }
        currentCardHeight = newHeight
        if stage == .opening || stage == .open {
            // Re-pin top edge immediately so growing or shrinking never leaves a gap below the toolbar.
            applyPinnedFrame(cardHeight: newHeight)
        }
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closePanel()
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 { // Escape
                self?.closePanel()
                return nil
            }
            return event
        }
    }

    private func removeDismissMonitors() {
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor); self.globalClickMonitor = nil }
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor); self.localKeyMonitor = nil }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard stage == .open else { return }
        // If the user clicked the status item button itself, let `toggleFromStatusItem` close it once
        // instead of closing here and immediately reopening on the button's action.
        if let button = statusItem?.button, let buttonWindow = button.window {
            let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
            if buttonRect.contains(NSEvent.mouseLocation) { return }
        }
        closePanel()
    }

    // MARK: - Settings window

    func openSettings() {
        closePanel()
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let host = NSHostingView(rootView: SettingsView(model: model))
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: host.fittingSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Headroom Settings"
        win.isReleasedWhenClosed = false
        win.contentView = host
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = win
    }
}

/// Wraps `Panel` with Spears System's exact 14px `superellipse(2)` squircle shell, machined top bevel,
/// 3-layer ambient shadow, and Apple-style fluid spring warp into/out of the menu bar status item.
struct MenuBarShell: View {
    let model: Model
    let presentation: PanelPresentation
    let topGap: CGFloat
    let shadowSide: CGFloat
    let shadowBottom: CGFloat
    let onHeightChange: (CGFloat) -> Void
    let onOpenSettings: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let open = presentation.isPresented
        let anchor = UnitPoint(x: presentation.anchorX, y: 0)
        let enterAnim: Animation? = reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84, blendDuration: 0)
        let exitAnim: Animation? = reduceMotion ? nil : .timingCurve(0.4, 0, 0.2, 1, duration: 0.17)

        Panel(model: model, onOpenSettings: onOpenSettings)
            .spearsPanelSurface()
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeightChange($0) }
            .scaleEffect(
                x: open || reduceMotion ? 1.0 : 0.38,
                y: open || reduceMotion ? 1.0 : 0.12,
                anchor: anchor
            )
            .offset(y: open || reduceMotion ? 0 : -14)
            .blur(radius: open || reduceMotion ? 0 : 2.5)
            .opacity(open ? 1 : 0)
            .animation(open ? enterAnim : exitAnim, value: open)
            .padding(.top, topGap)
            .padding(.horizontal, shadowSide)
            .padding(.bottom, shadowBottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
