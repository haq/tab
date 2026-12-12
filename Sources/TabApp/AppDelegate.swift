import AppKit
import ApplicationServices
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let controller = SwitcherController()
    private var permissionPollTimer: Timer?

    private var statusMenuItem: NSMenuItem!
    private var permissionMenuItem: NSMenuItem!
    private var spaceFilterMenuItem: NSMenuItem!
    private var launchAtLoginMenuItem: NSMenuItem!

    private let currentSpaceOnlyKey = "TabCurrentSpaceOnly"

    func applicationDidFinishLaunching(_ notification: Notification) {
        SkyLightBridge.initialize()

        let currentSpaceOnly = UserDefaults.standard.bool(forKey: currentSpaceOnlyKey)
        WindowTracker.shared.currentSpaceOnly = currentSpaceOnly

        setupMenuBar(currentSpaceOnly: currentSpaceOnly)

        controller.onStatsUpdated = { [weak self] stats in
            self?.updateStatusWithLatency(stats)
        }

        WindowTracker.shared.start()

        if AXIsProcessTrusted() {
            activateInterceptor()
        } else {
            promptForAccessibilityPermission()
            startPermissionPolling()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stopIntercepting()
        permissionPollTimer?.invalidate()
    }

    // MARK: - Minimal Menu Bar

    private func setupMenuBar(currentSpaceOnly: Bool) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateStatusIcon(active: AXIsProcessTrusted())

        let menu = NSMenu()

        permissionMenuItem = NSMenuItem(
            title: "Grant Accessibility Permission…",
            action: #selector(openAccessibilitySettings),
            keyEquivalent: ""
        )
        permissionMenuItem.target = self
        permissionMenuItem.isHidden = AXIsProcessTrusted()
        menu.addItem(permissionMenuItem)

        statusMenuItem = NSMenuItem(title: "Active", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        menu.addItem(.separator())

        spaceFilterMenuItem = NSMenuItem(
            title: "Current Space Only",
            action: #selector(toggleCurrentSpaceOnly),
            keyEquivalent: ""
        )
        spaceFilterMenuItem.target = self
        spaceFilterMenuItem.state = currentSpaceOnly ? .on : .off
        menu.addItem(spaceFilterMenuItem)

        launchAtLoginMenuItem = NSMenuItem(
            title: "Launch at Login",
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        launchAtLoginMenuItem.target = self
        launchAtLoginMenuItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(launchAtLoginMenuItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Tab", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func updateStatusIcon(active: Bool) {
        guard let button = statusItem.button else { return }
        if active {
            button.image = Self.makeMenuBarIcon()
        } else if let warn = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Tab Needs Permission") {
            warn.isTemplate = true
            button.image = warn
        }
    }

    /// Minimalist 18x18 template icon matching Tab's 3-row list switcher silhouette.
    private static func makeMenuBarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            // Top bar (subtle)
            NSColor.black.withAlphaComponent(0.45).setFill()
            NSBezierPath(roundedRect: NSRect(x: 3.0, y: 12.2, width: 12.0, height: 2.3), xRadius: 1.0, yRadius: 1.0).fill()

            // Middle active bar (crisp solid, slightly wider & taller)
            NSColor.black.setFill()
            NSBezierPath(roundedRect: NSRect(x: 2.0, y: 7.4, width: 14.0, height: 3.2), xRadius: 1.3, yRadius: 1.3).fill()

            // Bottom bar (subtle)
            NSColor.black.withAlphaComponent(0.45).setFill()
            NSBezierPath(roundedRect: NSRect(x: 3.0, y: 3.5, width: 12.0, height: 2.3), xRadius: 1.0, yRadius: 1.0).fill()

            return true
        }
        img.isTemplate = true
        return img
    }

    private func updateStatusWithLatency(_ stats: TimingStats) {
        guard stats.totalSwitches > 0 else { return }
        statusMenuItem.title = String(format: "Active · %.2f ms", stats.lastFocusLatencyMs)
    }

    // MARK: - Accessibility Permission & Interceptor

    private func activateInterceptor() {
        let ok = controller.startIntercepting()
        updateStatusIcon(active: ok)
        permissionMenuItem.isHidden = ok
        statusMenuItem.title = ok ? "Active" : "Accessibility Required"
        if ok {
            WindowTracker.shared.refreshNowAsync()
        }
    }

    private func promptForAccessibilityPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        statusMenuItem.title = "Accessibility Required"
        permissionMenuItem.isHidden = false
        updateStatusIcon(active: false)
    }

    private func startPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            guard let self = self else {
                timer.invalidate()
                return
            }
            if AXIsProcessTrusted() {
                timer.invalidate()
                self.permissionPollTimer = nil
                self.activateInterceptor()
            }
        }
    }

    // MARK: - Menu Actions

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleCurrentSpaceOnly() {
        let next = !WindowTracker.shared.currentSpaceOnly
        WindowTracker.shared.currentSpaceOnly = next
        UserDefaults.standard.set(next, forKey: currentSpaceOnlyKey)
        spaceFilterMenuItem.state = next ? .on : .off
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                launchAtLoginMenuItem.state = .off
            } else {
                try SMAppService.mainApp.register()
                launchAtLoginMenuItem.state = .on
            }
        } catch {
            // Ignored when running from outside /Applications if not yet registered
        }
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}
