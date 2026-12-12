import ApplicationServices
import Carbon
import Foundation
import os

enum HotkeyAction {
    case openAndStep(direction: Int, timestamp: UInt64)
    case step(direction: Int)
    case commit(timestamp: UInt64)
    case cancel
    case closeSelected
    case quitSelectedApp
}

/// Captures `Cmd+Tab` at the HID level (`cghidEventTap`) on a dedicated `.userInteractive` thread,
/// completely hijacking macOS's native Dock App Switcher with sub-millisecond dispatch latency.
final class HotkeyInterceptor: @unchecked Sendable {
    var onAction: ((HotkeyAction) -> Void)?

    private var stateLock = os_unfair_lock()
    private var _isSwitcherActive = false
    private var swallowedKeys: Set<Int64> = []

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?

    var isSwitcherActive: Bool {
        get {
            os_unfair_lock_lock(&stateLock)
            let val = _isSwitcherActive
            os_unfair_lock_unlock(&stateLock)
            return val
        }
        set {
            os_unfair_lock_lock(&stateLock)
            _isSwitcherActive = newValue
            if !newValue {
                swallowedKeys.removeAll(keepingCapacity: true)
            }
            os_unfair_lock_unlock(&stateLock)
        }
    }

    var isRunning: Bool {
        eventTap != nil
    }

    /// Attempts to install and start the HID-level event tap on a dedicated high-priority thread.
    /// Returns true if the tap was successfully created (requires Accessibility permission).
    @discardableResult
    func start() -> Bool {
        guard eventTap == nil else { return true }

        let eventMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: eventTapCallback,
            userInfo: refcon
        ) else {
            return false
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source

        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            let rl = CFRunLoopGetCurrent()
            self?.tapRunLoop = rl
            if let source = source {
                CFRunLoopAddSource(rl, source, .commonModes)
            }
            CGEvent.tapEnable(tap: tap, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "com.tab.event-tap-hid"
        thread.qualityOfService = .userInteractive
        tapThread = thread
        thread.start()
        ready.wait()

        return true
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let rl = tapRunLoop {
            if let source = runLoopSource {
                CFRunLoopRemoveSource(rl, source, .commonModes)
            }
            CFRunLoopStop(rl)
        }
        eventTap = nil
        runLoopSource = nil
        tapRunLoop = nil
        tapThread = nil
        isSwitcherActive = false
    }

    fileprivate func handleEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        // Immediately re-enable if macOS ever disables the tap due to timeout
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags

        if type == .flagsChanged {
            let active = isSwitcherActive
            if active && !flags.contains(.maskCommand) {
                let now = HighResClock.now()
                isSwitcherActive = false
                onAction?(.commit(timestamp: now))
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .keyUp {
            os_unfair_lock_lock(&stateLock)
            let shouldSwallow = swallowedKeys.remove(keyCode) != nil
            os_unfair_lock_unlock(&stateLock)
            return shouldSwallow ? nil : Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        let hasCmd = flags.contains(.maskCommand)
        let hasShift = flags.contains(.maskShift)
        let hasCtrl = flags.contains(.maskControl)
        let hasOpt = flags.contains(.maskAlternate)

        let active = isSwitcherActive

        if !active {
            // Trigger: Cmd+Tab or Cmd+Shift+Tab (ignoring Ctrl+Cmd+Tab / Opt+Cmd+Tab)
            if keyCode == Int64(kVK_Tab) && hasCmd && !hasCtrl && !hasOpt {
                let now = HighResClock.now()
                os_unfair_lock_lock(&stateLock)
                _isSwitcherActive = true
                swallowedKeys.insert(keyCode)
                os_unfair_lock_unlock(&stateLock)

                let dir = hasShift ? -1 : 1
                onAction?(.openAndStep(direction: dir, timestamp: now))
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        // Switcher is ACTIVE
        if !hasCmd {
            // Safety catch: if Cmd was somehow released without flagsChanged firing
            let now = HighResClock.now()
            isSwitcherActive = false
            onAction?(.commit(timestamp: now))
            return Unmanaged.passUnretained(event)
        }

        switch Int(keyCode) {
        case kVK_Tab:
            markSwallowed(keyCode)
            onAction?(.step(direction: hasShift ? -1 : 1))
            return nil

        case kVK_ANSI_Grave: // Cmd+` steps backwards while switcher is open
            markSwallowed(keyCode)
            onAction?(.step(direction: -1))
            return nil

        case kVK_DownArrow:
            markSwallowed(keyCode)
            onAction?(.step(direction: 1))
            return nil

        case kVK_UpArrow:
            markSwallowed(keyCode)
            onAction?(.step(direction: -1))
            return nil

        case kVK_Escape:
            markSwallowed(keyCode)
            isSwitcherActive = false
            onAction?(.cancel)
            return nil

        case kVK_Return, kVK_ANSI_KeypadEnter:
            let now = HighResClock.now()
            markSwallowed(keyCode)
            isSwitcherActive = false
            onAction?(.commit(timestamp: now))
            return nil

        case kVK_ANSI_W:
            markSwallowed(keyCode)
            onAction?(.closeSelected)
            return nil

        case kVK_ANSI_Q:
            markSwallowed(keyCode)
            onAction?(.quitSelectedApp)
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    @inline(__always)
    private func markSwallowed(_ keyCode: Int64) {
        os_unfair_lock_lock(&stateLock)
        swallowedKeys.insert(keyCode)
        os_unfair_lock_unlock(&stateLock)
    }
}

private func eventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon = refcon else {
        return Unmanaged.passUnretained(event)
    }
    let interceptor = Unmanaged<HotkeyInterceptor>.fromOpaque(refcon).takeUnretainedValue()
    return interceptor.handleEvent(proxy: proxy, type: type, event: event)
}
