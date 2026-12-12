import AppKit
import ApplicationServices
import Foundation
import os

/// Coordinates the lock-protected state machine between:
/// - `HotkeyInterceptor` (dedicated HID event tap thread)
/// - `WindowTracker` (RAM MRU cache + SkyLight focus)
/// - `SwitcherPanel` (pre-warmed zero-animation main-thread overlay)
final class SwitcherController: @unchecked Sendable {
    let interceptor = HotkeyInterceptor()
    let panel = SwitcherPanel()

    private var lock = os_unfair_lock()
    private var sessionID: UInt64 = 0
    private var isActive = false
    private var items: [WindowRowSnapshot] = []
    private var selectedIndex: Int = 0
    private var stats = TimingStats()

    var onStatsUpdated: ((TimingStats) -> Void)?

    init() {
        interceptor.onAction = { [weak self] action in
            self?.handleHotkeyAction(action)
        }

        panel.onRowHover = { [weak self] idx in
            self?.selectIndexFromUI(idx)
        }

        panel.onRowClick = { [weak self] idx in
            self?.commitIndexFromUI(idx)
        }
    }

    @discardableResult
    func startIntercepting() -> Bool {
        interceptor.start()
    }

    func stopIntercepting() {
        interceptor.stop()
        DispatchQueue.main.async { [weak self] in
            self?.panel.hideInstant()
        }
    }

    func currentStats() -> TimingStats {
        os_unfair_lock_lock(&lock)
        let copy = stats
        os_unfair_lock_unlock(&lock)
        return copy
    }

    // MARK: - Hot Path Action Handling (Invoked on HID Event Tap Thread)

    private func handleHotkeyAction(_ action: HotkeyAction) {
        switch action {
        case .openAndStep(let direction, let timestamp):
            let snapshot = WindowTracker.shared.getSortedSnapshot()
            guard !snapshot.isEmpty else {
                interceptor.isSwitcherActive = false
                return
            }

            let initialIndex: Int
            if snapshot.count == 1 {
                initialIndex = 0
            } else if direction > 0 {
                initialIndex = 1
            } else {
                initialIndex = snapshot.count - 1
            }

            os_unfair_lock_lock(&lock)
            sessionID &+= 1
            let currentSession = sessionID
            isActive = true
            items = snapshot
            selectedIndex = initialIndex
            os_unfair_lock_unlock(&lock)

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                os_unfair_lock_lock(&self.lock)
                let stillSame = (self.sessionID == currentSession && self.isActive)
                let renderItems = self.items
                let renderIdx = self.selectedIndex
                os_unfair_lock_unlock(&self.lock)

                // Fast-tap optimization: if user already released Cmd before main thread ran,
                // skip drawing completely for zero flicker!
                guard stillSame else { return }

                self.panel.show(items: renderItems, selectedIndex: renderIdx)
                let showMs = HighResClock.elapsedMs(since: timestamp)

                os_unfair_lock_lock(&self.lock)
                self.stats.lastShowLatencyMs = showMs
                let updated = self.stats
                os_unfair_lock_unlock(&self.lock)
                self.onStatsUpdated?(updated)
            }

        case .step(let direction):
            os_unfair_lock_lock(&lock)
            guard isActive, !items.isEmpty else {
                os_unfair_lock_unlock(&lock)
                return
            }
            let count = items.count
            selectedIndex = ((selectedIndex + direction) % count + count) % count
            let currentSession = sessionID
            let newIdx = selectedIndex
            os_unfair_lock_unlock(&lock)

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                os_unfair_lock_lock(&self.lock)
                let stillSame = (self.sessionID == currentSession && self.isActive)
                os_unfair_lock_unlock(&self.lock)
                guard stillSame else { return }
                self.panel.updateSelection(to: newIdx)
            }

        case .commit(let timestamp):
            os_unfair_lock_lock(&lock)
            guard isActive, !items.isEmpty else {
                isActive = false
                sessionID &+= 1
                os_unfair_lock_unlock(&lock)
                DispatchQueue.main.async { [weak self] in self?.panel.hideInstant() }
                return
            }
            let target = items[min(selectedIndex, items.count - 1)]
            isActive = false
            sessionID &+= 1
            os_unfair_lock_unlock(&lock)

            // Execute SkyLight focus IMMEDIATELY on the high-priority tap thread (< 1ms!)
            _ = WindowTracker.shared.focusWindow(target.wid)
            let focusMs = HighResClock.elapsedMs(since: timestamp)

            os_unfair_lock_lock(&lock)
            stats.lastFocusLatencyMs = focusMs
            stats.totalSwitches += 1
            let updated = stats
            os_unfair_lock_unlock(&lock)

            DispatchQueue.main.async { [weak self] in
                self?.panel.hideInstant()
                self?.onStatsUpdated?(updated)
            }

        case .cancel:
            os_unfair_lock_lock(&lock)
            isActive = false
            sessionID &+= 1
            os_unfair_lock_unlock(&lock)

            DispatchQueue.main.async { [weak self] in
                self?.panel.hideInstant()
            }

        case .closeSelected:
            closeCurrentlySelectedWindow()

        case .quitSelectedApp:
            quitCurrentlySelectedApp()
        }
    }

    // MARK: - Mouse Selection

    private func selectIndexFromUI(_ idx: Int) {
        os_unfair_lock_lock(&lock)
        guard isActive, idx >= 0, idx < items.count else {
            os_unfair_lock_unlock(&lock)
            return
        }
        selectedIndex = idx
        os_unfair_lock_unlock(&lock)
        panel.updateSelection(to: idx)
    }

    private func commitIndexFromUI(_ idx: Int) {
        let now = HighResClock.now()
        os_unfair_lock_lock(&lock)
        guard isActive, idx >= 0, idx < items.count else {
            os_unfair_lock_unlock(&lock)
            return
        }
        let target = items[idx]
        isActive = false
        sessionID &+= 1
        os_unfair_lock_unlock(&lock)

        interceptor.isSwitcherActive = false
        panel.hideInstant()

        _ = WindowTracker.shared.focusWindow(target.wid)
        let focusMs = HighResClock.elapsedMs(since: now)

        os_unfair_lock_lock(&lock)
        stats.lastFocusLatencyMs = focusMs
        stats.totalSwitches += 1
        let updated = stats
        os_unfair_lock_unlock(&lock)
        onStatsUpdated?(updated)
    }

    // MARK: - Power-User Window Actions (Cmd+W / Cmd+Q while switcher is open)

    private func closeCurrentlySelectedWindow() {
        os_unfair_lock_lock(&lock)
        guard isActive, !items.isEmpty else {
            os_unfair_lock_unlock(&lock)
            return
        }
        let idx = min(selectedIndex, items.count - 1)
        let target = items[idx]
        items.remove(at: idx)
        if items.isEmpty {
            isActive = false
            sessionID &+= 1
        } else {
            selectedIndex = min(idx, items.count - 1)
        }
        let currentSession = sessionID
        let remaining = items
        let newIdx = selectedIndex
        let activeAfter = isActive
        os_unfair_lock_unlock(&lock)

        if !activeAfter {
            interceptor.isSwitcherActive = false
        }

        WindowTracker.shared.removeWindowOptimistically(target.wid)

        // Press the window's close button via AX off the hot thread
        if let entry = WindowTracker.shared.entry(for: target.wid), let axEl = entry.axElement {
            DispatchQueue.global(qos: .userInitiated).async {
                var closeBtnRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(axEl, kAXCloseButtonAttribute as CFString, &closeBtnRef) == .success,
                   let btnRef = closeBtnRef,
                   CFGetTypeID(btnRef) == AXUIElementGetTypeID()
                {
                    let closeBtn = unsafeBitCast(btnRef, to: AXUIElement.self)
                    AXUIElementPerformAction(closeBtn, kAXPressAction as CFString)
                }
            }
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if !activeAfter {
                self.panel.hideInstant()
                return
            }
            os_unfair_lock_lock(&self.lock)
            let stillSame = (self.sessionID == currentSession && self.isActive)
            os_unfair_lock_unlock(&self.lock)
            guard stillSame else { return }
            self.panel.show(items: remaining, selectedIndex: newIdx)
        }
    }

    private func quitCurrentlySelectedApp() {
        os_unfair_lock_lock(&lock)
        guard isActive, !items.isEmpty else {
            os_unfair_lock_unlock(&lock)
            return
        }
        let idx = min(selectedIndex, items.count - 1)
        let targetPid = items[idx].pid
        items.removeAll { $0.pid == targetPid }
        if items.isEmpty {
            isActive = false
            sessionID &+= 1
        } else {
            selectedIndex = min(idx, items.count - 1)
        }
        let currentSession = sessionID
        let remaining = items
        let newIdx = selectedIndex
        let activeAfter = isActive
        os_unfair_lock_unlock(&lock)

        if !activeAfter {
            interceptor.isSwitcherActive = false
        }

        NSRunningApplication(processIdentifier: targetPid)?.terminate()

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if !activeAfter {
                self.panel.hideInstant()
                return
            }
            os_unfair_lock_lock(&self.lock)
            let stillSame = (self.sessionID == currentSession && self.isActive)
            os_unfair_lock_unlock(&self.lock)
            guard stillSame else { return }
            self.panel.show(items: remaining, selectedIndex: newIdx)
        }
    }
}
