import AppKit
import Combine
import Foundation
import GaugeCore
import SwiftUI

@MainActor
private final class BorderlessKeyPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

@MainActor
public final class PopoverPanelController: NSObject, NSWindowDelegate {
    public static let popoverWidth: CGFloat = 372, minHeight: CGFloat = 320, maxHeight: CGFloat = 780
    private let appState: AppState
    private let router: PopoverRouter
    private let onQuit: () -> Void
    private var statusItem: NSStatusItem?
    private let panel: BorderlessKeyPanel
    private let hostingView: NSHostingView<PopoverRootView>
    private var currentHeight: CGFloat = 600
    private var globalClickMonitor, localKeyMonitor: Any?
    private var cancellables: Set<AnyCancellable> = []

    public init(appState: AppState, router: PopoverRouter, onQuit: @escaping () -> Void) {
        self.appState = appState
        self.router = router
        self.onQuit = onQuit
        self.panel = BorderlessKeyPanel(contentRect: NSRect(x: 0, y: 0, width: Self.popoverWidth, height: 600), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        self.hostingView = NSHostingView(rootView: PopoverRootView(appState: appState, router: router))
        super.init()
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        hostingView.rootView = PopoverRootView(appState: appState, router: router) { [weak self] in self?.updateHeight($0) }
        hostingView.frame = NSRect(x: 0, y: 0, width: Self.popoverWidth, height: currentHeight)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView
        panel.onEscape = { [weak self] in self?.handleEscapeKey() }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = item.button {
            btn.image = GaugeArtwork.trayTemplateImage(choice: appState.iconChoice)
            btn.toolTip = "Gauge"
            btn.target = self
            btn.action = #selector(statusItemClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        applyTheme(appState.theme)
        appState.$theme.receive(on: RunLoop.main).sink { [weak self] in self?.applyTheme($0) }.store(in: &cancellables)
    }

    public func updateIcon(_ choice: AppIconChoice) { statusItem?.button?.image = GaugeArtwork.trayTemplateImage(choice: choice) }
    private func applyTheme(_ theme: AppTheme) { panel.appearance = theme == .system ? nil : NSAppearance(named: theme == .dark ? .darkAqua : .aqua) }

    @objc private func statusItemClicked(_ sender: AnyObject?) {
        guard let ev = NSApp.currentEvent, ev.type == .rightMouseUp || ev.modifierFlags.contains(.control) else {
            togglePopover()
            return
        }
        let menu = NSMenu()
        for (title, sel, key) in [("Refresh now", #selector(menuRefreshNow), "r"), ("", nil, ""), ("Quit", #selector(menuQuit), "q")] as [(String, Selector?, String)] {
            if let sel {
                let item = NSMenuItem(title: title, action: sel, keyEquivalent: key)
                item.target = self
                menu.addItem(item)
            } else { menu.addItem(.separator()) }
        }
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func menuRefreshNow() { Task { await appState.refreshAll() } }
    @objc private func menuQuit() { onQuit() }
    public func togglePopover() { panel.isVisible ? hidePopover() : showPopover() }
    public func handleReopen() { showPopover() }
    public func windowDidResignKey(_ notification: Notification) { if panel.isVisible { hidePopover() } }

    public func showPopover() {
        positionUnderStatusItem(height: currentHeight)
        panel.orderFrontRegardless()
        panel.makeKey()
        appState.setPopoverVisible(true)
        installTransientMonitors()
    }
    public func hidePopover() {
        removeTransientMonitors()
        if panel.isVisible { panel.orderOut(nil) }
        appState.setPopoverVisible(false)
    }
    private func handleEscapeKey() {
        if router.isEditingInput {
            router.onCancelEditing?()
            panel.makeFirstResponder(nil)
            router.isEditingInput = false
        } else { hidePopover() }
    }
    private func installTransientMonitors() {
        removeTransientMonitors()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible else { return }
                let loc = NSEvent.mouseLocation
                if self.statusItem?.button?.window?.frame.contains(loc) == true { return }
                if !self.panel.frame.contains(loc) { self.hidePopover() }
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            MainActor.assumeIsolated { self?.handleEscapeKey() }
            return nil
        }
    }
    private func removeTransientMonitors() {
        if let m = globalClickMonitor { NSEvent.removeMonitor(m) }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m) }
        globalClickMonitor = nil
        localKeyMonitor = nil
    }
    private func positionUnderStatusItem(height: CGFloat) {
        currentHeight = max(Self.minHeight, min(Self.maxHeight, ceil(height)))
        let visible = (statusItem?.button?.window?.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var x = visible.midX - Self.popoverWidth / 2, topY = visible.maxY - 6
        if let btn = statusItem?.button, let btnWin = btn.window {
            let rect = btnWin.convertToScreen(btn.convert(btn.bounds, to: nil))
            x = rect.midX - Self.popoverWidth / 2
            topY = rect.minY - 6
        }
        let clampedX = max(visible.minX + 8, min(visible.maxX - Self.popoverWidth - 8, x))
        panel.setFrame(NSRect(x: round(clampedX), y: round(max(visible.minY + 8, topY - currentHeight)), width: Self.popoverWidth, height: currentHeight), display: true)
    }
    private func updateHeight(_ measured: CGFloat) {
        let targetH = max(Self.minHeight, min(Self.maxHeight, ceil(measured)))
        guard abs(targetH - currentHeight) > 1 else { return }
        let old = panel.frame
        currentHeight = targetH
        let frame = NSRect(x: old.origin.x, y: old.maxY - targetH, width: Self.popoverWidth, height: targetH)
        if !panel.isVisible || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.setFrame(frame, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }
        }
    }
    public static func exportScreenshots(to directory: URL, appState: AppState, router: PopoverRouter) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        appState.isPopoverVisible = true
        let shots: [(String, AppTheme, Bool, String?, CGFloat)] = [
            ("overview-light.png", .light, false, nil, 710), ("overview-dark.png", .dark, false, nil, 710),
            ("settings-dark.png", .dark, true, nil, 620), ("settings-light.png", .light, true, "general", 760),
            ("detail-dark.png", .dark, true, "google/connection", 760),
        ]
        for (name, theme, settings, route, height) in shots {
            appState.setTheme(theme)
            if settings { router.openSettings(routeString: route) } else { router.closeSettings() }
            let size = NSSize(width: popoverWidth, height: height)
            let hosting = NSHostingView(rootView: PopoverRootView(appState: appState, router: router).environment(\.colorScheme, theme == .dark ? .dark : .light))
            hosting.frame = NSRect(origin: .zero, size: size)
            let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            win.isOpaque = false
            win.backgroundColor = .clear
            win.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
            win.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(80))
            hosting.layoutSubtreeIfNeeded()
            if let rep = GaugeArtwork.makeRetinaRep(size: size) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent(name), options: .atomic)
            }
            win.orderOut(nil)
        }
        appState.isPopoverVisible = false
    }
}
