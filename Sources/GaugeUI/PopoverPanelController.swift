import AppKit
import Combine
import Foundation
import GaugeCore
import SwiftUI

@MainActor
public final class PopoverPanelController: NSObject, NSPopoverDelegate {
    public static let popoverWidth: CGFloat = 372, minHeight: CGFloat = 320, maxHeight: CGFloat = 780
    private let appState: AppState
    private let router: PopoverRouter
    private let onQuit: () -> Void
    private var statusItem: NSStatusItem?
    private let popover: NSPopover
    private let hostingController: NSHostingController<PopoverRootView>
    private var lastStatusRenderKey: String = ""
    private var cancellables: Set<AnyCancellable> = []

    public init(appState: AppState, router: PopoverRouter, onQuit: @escaping () -> Void) {
        self.appState = appState
        self.router = router
        self.onQuit = onQuit
        let hosting = NSHostingController(rootView: PopoverRootView(appState: appState, router: router))
        hosting.sizingOptions = .preferredContentSize
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        pop.contentViewController = hosting
        self.hostingController = hosting
        self.popover = pop
        super.init()

        pop.delegate = self
        hosting.view.layoutSubtreeIfNeeded()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            btn.toolTip = "Gauge"
            btn.target = self
            btn.action = #selector(statusItemClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        applyTheme(appState.theme)
        updateStatusButton(force: true)
        appState.$theme.receive(on: RunLoop.main).sink { [weak self] in self?.applyTheme($0) }.store(in: &cancellables)
        appState.$iconChoice.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateStatusButton() }.store(in: &cancellables)
        appState.$menuBarStyle.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateStatusButton() }.store(in: &cancellables)
        appState.$overview.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateStatusButton() }.store(in: &cancellables)
    }

    public func updateIcon(_ choice: AppIconChoice) { updateStatusButton(force: true) }

    private func updateStatusButton(force: Bool = false) {
        guard let item = statusItem, let btn = item.button else { return }
        let summary = MenuBarSummary.from(overview: appState.overview)
        let pInt = summary.map { Int($0.primaryPercent.rounded()) }
        let sInt = summary?.secondaryPercent.map { Int($0.rounded()) }
        let key = "\(appState.iconChoice.rawValue)|\(appState.menuBarStyle.rawValue)|\(pInt ?? -1)|\(sInt ?? -1)"
        guard force || key != lastStatusRenderKey else { return }
        lastStatusRenderKey = key

        btn.title = ""
        btn.attributedTitle = NSAttributedString()
        btn.imagePosition = .imageOnly
        switch appState.menuBarStyle {
        case .icon:
            item.length = NSStatusItem.squareLength
            btn.image = GaugeArtwork.trayTemplateImage(choice: appState.iconChoice)
        case .bars:
            item.length = NSStatusItem.squareLength
            if let summary {
                btn.image = GaugeArtwork.trayBarsTemplateImage(primary: summary.primaryPercent, secondary: summary.secondaryPercent)
            } else {
                btn.image = GaugeArtwork.trayTemplateImage(choice: appState.iconChoice)
            }
        case .iconPercent:
            item.length = NSStatusItem.squareLength
            if let summary {
                btn.image = GaugeArtwork.trayArcIconTemplateImage(choice: appState.iconChoice, percent: summary.primaryPercent)
            } else {
                btn.image = GaugeArtwork.trayTemplateImage(choice: appState.iconChoice)
            }
        }
        if let summary, let pInt {
            btn.toolTip = summary.label.isEmpty ? "Gauge · \(pInt)% left" : "Gauge · \(summary.label) \(pInt)% left"
        } else {
            btn.toolTip = "Gauge"
        }
    }

    private func applyTheme(_ theme: AppTheme) {
        popover.appearance = theme == .system ? nil : NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
    }

    @objc private func statusItemClicked(_ sender: AnyObject?) {
        guard let ev = NSApp.currentEvent, ev.type == .rightMouseUp || ev.modifierFlags.contains(.control) else {
            togglePopover(sender)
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

    public func togglePopover(_ sender: AnyObject? = nil) {
        if popover.isShown { popover.performClose(sender) } else { showPopover() }
    }

    public func handleReopen() { showPopover() }

    public func showPopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.contentViewController?.view.window?.makeKey()
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        applyTheme(appState.theme)
        appState.setPopoverVisible(true)
        hostingController.view.layoutSubtreeIfNeeded()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        let popWindow = popover.contentViewController?.view.window
        popWindow?.makeKey()
        NSApplication.shared.activate(ignoringOtherApps: true)
        clearInitialFocus(in: popWindow)
    }

    public func popoverDidShow(_ notification: Notification) {
        clearInitialFocus(in: popover.contentViewController?.view.window)
    }

    private func clearInitialFocus(in window: NSWindow?) {
        guard !router.isEditingInput else { return }
        window?.makeFirstResponder(nil)
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, !self.router.isEditingInput else { return }
            window?.makeFirstResponder(nil)
        }
    }

    public func hidePopover() {
        if popover.isShown { popover.performClose(nil) } else { appState.setPopoverVisible(false) }
    }

    public func popoverShouldClose(_ popover: NSPopover) -> Bool {
        if router.isEditingInput, let ev = NSApp.currentEvent, ev.type == .keyDown, ev.keyCode == 53 {
            router.onCancelEditing?()
            popover.contentViewController?.view.window?.makeFirstResponder(nil)
            router.isEditingInput = false
            return false
        }
        return true
    }

    public func popoverDidClose(_ notification: Notification) {
        appState.setPopoverVisible(false)
    }

    public static func exportScreenshots(to directory: URL, appState: AppState, router: PopoverRouter) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        appState.isPopoverVisible = true
        let shots: [(String, AppTheme, Bool, String?, CGFloat)] = [
            ("overview-light.png", .light, false, nil, 620), ("overview-dark.png", .dark, false, nil, 620),
            ("settings-dark.png", .dark, true, nil, 560), ("settings-light.png", .light, true, "general", 950),
            ("detail-dark.png", .dark, true, "google/connection", 560),
            ("colab-detail-dark.png", .dark, true, "colab/connection", 500),
        ]
        for (name, theme, settings, route, height) in shots {
            appState.setTheme(theme)
            if settings { router.openSettings(routeString: route) } else { router.closeSettings() }
            let size = NSSize(width: popoverWidth, height: height)
            let hosting = NSHostingView(rootView: PopoverRootView(appState: appState, router: router, standaloneCard: true).environment(\.colorScheme, theme == .dark ? .dark : .light))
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
