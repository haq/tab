import AppKit
import ApplicationServices
import CSkyLight
import Foundation
import os

/// Maintains an always-warm, lock-free-biased MRU table of every switchable window across all Spaces.
///
/// Key performance principles:
/// 1. Hotkey press NEVER performs AX IPC or disk I/O — it reads directly from the RAM snapshot under `os_unfair_lock`.
/// 2. All AXObserver callbacks & window metadata refreshes run on a dedicated background thread with a 250ms AX timeout.
/// 3. App icons are pre-rendered to crisp 24x24 images once per PID.
/// 4. Cross-Space window titles/AX handles are discovered asynchronously via `_AXUIElementCreateWithRemoteToken`.
final class WindowTracker: @unchecked Sendable {
    static let shared = WindowTracker()

    var currentSpaceOnly: Bool = false

    private var lock = os_unfair_lock()
    private var entriesByWid: [CGWindowID: WindowEntry] = [:]
    private var mruCounter: UInt64 = 1
    private var cachedSpaceSnapshot = SpaceSnapshot(
        spaceIDToIndex: [:],
        fullscreenSpaceIDs: [],
        activeSpaceIDs: [],
        orderedSpaceIDs: [],
        windowToSpaceID: [:]
    )

    /// Cached pre-scaled app icons keyed by PID (and bundle ID fallback)
    private var iconCacheByPid: [pid_t: NSImage] = [:]
    private var appMetaByPid: [pid_t: (name: String, bundleID: String?, isRegular: Bool, isHidden: Bool)] = [:]

    /// Dedicated background AXObserver thread & RunLoop
    private var axThread: Thread?
    private var axRunLoop: CFRunLoop?
    private let focusQueue = DispatchQueue(label: "com.tab.focus-hotpath", qos: .userInteractive)
    private let axQueue = DispatchQueue(label: "com.tab.ax-worker", qos: .userInitiated)
    private let remoteProbeQueue = DispatchQueue(label: "com.tab.remote-ax-probe", qos: .utility)

    /// Per-PID AXObservers (accessed exclusively on `axThread`)
    private var observersByPid: [pid_t: AXObserver] = [:]
    private var appElementsByPid: [pid_t: AXUIElement] = [:]
    private var probedCrossSpaceWids: Set<CGWindowID> = []

    private let myPid = ProcessInfo.processInfo.processIdentifier
    private var isStarted = false
    private var periodicSyncTimer: DispatchSourceTimer?

    /// Optional callback invoked on main queue if the list updates while switcher is visible
    var onWindowsUpdated: (() -> Void)?

    private init() {}

    // MARK: - Lifecycle

    func start() {
        guard !isStarted else { return }
        isStarted = true

        SkyLightBridge.initialize()
        startAXObserverThread()
        subscribeWorkspaceNotifications()

        // Seed cache immediately in background
        axQueue.async { [weak self] in
            self?.fullRefresh(isInitialSeed: true)
        }

        // Light periodic reconciliation every 2.5s to catch any missed minimized/closed/cross-Space windows
        let timer = DispatchSource.makeTimerSource(queue: axQueue)
        timer.schedule(deadline: .now() + 2.5, repeating: 2.5, leeway: .milliseconds(300))
        timer.setEventHandler { [weak self] in
            self?.reconcileWithWindowServer()
        }
        timer.resume()
        periodicSyncTimer = timer
    }

    func refreshNowAsync() {
        axQueue.async { [weak self] in
            self?.fullRefresh(isInitialSeed: false)
        }
    }

    // MARK: - Hot Path Reads (Sub-Microsecond, Zero IPC)

    /// Returns a snapshot of switchable windows sorted in strict MRU order.
    /// Safe to call from ANY thread (including high-priority CGEventTap thread).
    func getSortedSnapshot() -> [WindowRowSnapshot] {
        let filterCurrentSpace = currentSpaceOnly
        os_unfair_lock_lock(&lock)
        let sorted = entriesByWid.values
            .filter { !filterCurrentSpace || $0.isOnCurrentSpace }
            .sorted { $0.mruSeq > $1.mruSeq }
        let result = sorted.map { entry in
            WindowRowSnapshot(
                wid: entry.wid,
                pid: entry.pid,
                title: entry.displayTitle,
                appName: entry.appName,
                icon: entry.icon,
                isMinimized: entry.isMinimized,
                isHidden: entry.isHidden,
                spaceIndex: entry.spaceIndex,
                isFullscreenSpace: entry.isFullscreenSpace,
                isOnCurrentSpace: entry.isOnCurrentSpace
            )
        }
        os_unfair_lock_unlock(&lock)
        return result
    }

    /// Looks up the full `WindowEntry` (including cached `AXUIElement`) for instant focus.
    func entry(for wid: CGWindowID) -> WindowEntry? {
        os_unfair_lock_lock(&lock)
        let found = entriesByWid[wid]
        os_unfair_lock_unlock(&lock)
        return found
    }

    /// Optimistically promotes `wid` to index 0 of MRU immediately on commit so rapid
    /// back-to-back Cmd+Tab toggles work with zero race conditions.
    func promoteWindowOptimistically(_ wid: CGWindowID) {
        os_unfair_lock_lock(&lock)
        if let entry = entriesByWid[wid] {
            mruCounter &+= 1
            entry.mruSeq = mruCounter
            entry.isMinimized = false
            entry.isHidden = false
        }
        os_unfair_lock_unlock(&lock)
    }

    /// Removes a window immediately (e.g. after Cmd+W in switcher).
    func removeWindowOptimistically(_ wid: CGWindowID) {
        os_unfair_lock_lock(&lock)
        entriesByWid.removeValue(forKey: wid)
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Hyper-Fast Window Focusing

    /// Focuses and raises a single specific window using SkyLight + immediate AXRaiseAction.
    /// `_SLPSSetFrontProcessWithOptions(..., 0x200)` switches the active process without raising
    /// sibling windows; `kAXRaiseAction` brings ONLY the target window to the front of z-order.
    @discardableResult
    func focusWindow(_ wid: CGWindowID) -> Double {
        let start = HighResClock.now()

        guard let entry = entry(for: wid) else {
            return HighResClock.elapsedMs(since: start)
        }

        let pid = entry.pid
        let wasMinimized = entry.isMinimized
        let wasHidden = entry.isHidden
        let wasOtherSpace = !entry.isOnCurrentSpace
        let cachedAX = entry.axElement

        // 1. Optimistic MRU update immediately
        promoteWindowOptimistically(wid)

        // 2. Immediately dispatch the complete raise + focus sequence on the dedicated
        //    .userInteractive focusQueue (never blocked by background axQueue refreshes,
        //    and never blocks the CGEventTap HID callback).
        focusQueue.async { [weak self] in
            // 2a. Unhide app if it was hidden (Cmd+H)
            if wasHidden {
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.15)
                AXUIElementSetAttributeValue(appEl, kAXHiddenAttribute as CFString, kCFBooleanFalse)
                NSRunningApplication(processIdentifier: pid)?.unhide()
            }

            // 2b. Resolve AXUIElement if not yet cached
            var axEl = cachedAX
            if axEl == nil, AXIsProcessTrusted() {
                axEl = self?.findAXWindowFast(pid: pid, wid: wid)
                if let resolved = axEl {
                    self?.cacheAXElement(resolved, for: wid)
                }
            }

            // 2c. Un-minimize first if window was minimized
            if let axEl = axEl {
                let isMin = wasMinimized || (Self.readAXBool(axEl, attr: kAXMinimizedAttribute as CFString) ?? false)
                if isMin {
                    AXUIElementSetAttributeValue(axEl, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
            }

            // 2d. SkyLight single-window frontmost + key window focus
            if let axEl = axEl {
                let fastOK = SkyLightBridge.focusWindowFast(pid: pid, wid: wid)
                // ALWAYS raise the specific window so it visually jumps to the top of z-order!
                let raiseErr = AXUIElementPerformAction(axEl, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(axEl, kAXMainAttribute as CFString, kCFBooleanTrue)

                // If SkyLight or AXRaise failed, fall back to standard app activation + raise
                if !fastOK || raiseErr != .success {
                    NSRunningApplication(processIdentifier: pid)?.activate()
                    AXUIElementPerformAction(axEl, kAXRaiseAction as CFString)
                }

                // Cross-Space or deminiaturize settle pass so key focus sticks cleanly
                if wasMinimized || wasOtherSpace {
                    usleep(12_000)
                    SkyLightBridge.focusWindowFast(pid: pid, wid: wid)
                    AXUIElementPerformAction(axEl, kAXRaiseAction as CFString)
                }
            } else {
                // No AX handle yet (e.g., cross-Space window before remote probe finishes):
                // use kCPSAllWindows + activate so the window ALWAYS comes to the front.
                if !SkyLightBridge.focusWindowAllFallback(pid: pid, wid: wid) {
                    NSRunningApplication(processIdentifier: pid)?.activate()
                } else {
                    NSRunningApplication(processIdentifier: pid)?.activate()
                }
            }
        }

        // Also fire SkyLight front-process right now on the calling thread when not hidden/minimized
        // so process activation begins before focusQueue even wakes up!
        if !wasHidden && !wasMinimized && cachedAX != nil {
            SkyLightBridge.focusWindowFast(pid: pid, wid: wid)
        }

        return HighResClock.elapsedMs(since: start)
    }

    private func findAXWindowFast(pid: pid_t, wid: CGWindowID) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.15)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement]
        else { return nil }

        for win in axWindows {
            if SkyLightBridge.windowID(for: win) == wid {
                AXUIElementSetMessagingTimeout(win, 0.15)
                return win
            }
        }
        return nil
    }

    private func cacheAXElement(_ element: AXUIElement, for wid: CGWindowID) {
        os_unfair_lock_lock(&lock)
        entriesByWid[wid]?.axElement = element
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Dedicated AXObserver Thread

    private func startAXObserverThread() {
        let semaphore = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            let rl = CFRunLoopGetCurrent()
            self?.axRunLoop = rl

            // Add a dummy port so the RunLoop stays alive even when 0 observers are attached
            var context = CFRunLoopSourceContext()
            if let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context) {
                CFRunLoopAddSource(rl, source, .defaultMode)
            }

            semaphore.signal()
            CFRunLoopRun()
        }
        thread.name = "com.tab.ax-observer-runloop"
        thread.qualityOfService = .userInitiated
        axThread = thread
        thread.start()
        semaphore.wait()
    }

    private func performOnAXThread(_ block: @escaping () -> Void) {
        guard let rl = axRunLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    private func attachAXObserver(for pid: pid_t) {
        guard pid != myPid, AXIsProcessTrusted() else { return }
        performOnAXThread { [weak self] in
            guard let self = self, self.observersByPid[pid] == nil, let rl = self.axRunLoop else { return }

            var observer: AXObserver?
            let err = AXObserverCreate(pid, axObserverCallback, &observer)
            guard err == .success, let obs = observer else { return }

            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.25)

            let notifications: [String] = [
                kAXFocusedWindowChangedNotification as String,
                kAXMainWindowChangedNotification as String,
                kAXWindowCreatedNotification as String,
                kAXUIElementDestroyedNotification as String,
                kAXWindowMiniaturizedNotification as String,
                kAXWindowDeminiaturizedNotification as String,
                kAXTitleChangedNotification as String,
            ]

            let refcon = Unmanaged.passUnretained(self).toOpaque()
            for notif in notifications {
                AXObserverAddNotification(obs, appEl, notif as CFString, refcon)
            }

            CFRunLoopAddSource(rl, AXObserverGetRunLoopSource(obs), .defaultMode)
            self.observersByPid[pid] = obs
            self.appElementsByPid[pid] = appEl
        }
    }

    private func detachAXObserver(for pid: pid_t) {
        performOnAXThread { [weak self] in
            guard let self = self, let obs = self.observersByPid.removeValue(forKey: pid) else { return }
            self.appElementsByPid.removeValue(forKey: pid)
            if let rl = self.axRunLoop {
                CFRunLoopRemoveSource(rl, AXObserverGetRunLoopSource(obs), .defaultMode)
            }
        }
    }

    fileprivate func handleAXNotification(element: AXUIElement, notification: String) {
        axQueue.async { [weak self] in
            guard let self = self else { return }
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success, pid != self.myPid else { return }

            switch notification {
            case kAXFocusedWindowChangedNotification,
                 kAXMainWindowChangedNotification:
                if let wid = SkyLightBridge.windowID(for: element) {
                    self.upsertAXWindow(element: element, wid: wid, pid: pid, promoteToFront: true)
                } else {
                    self.refreshFocusedWindow(for: pid)
                }

            case kAXWindowCreatedNotification:
                if let wid = SkyLightBridge.windowID(for: element) {
                    self.upsertAXWindow(element: element, wid: wid, pid: pid, promoteToFront: true)
                } else {
                    self.refreshAppWindows(pid: pid)
                }

            case kAXUIElementDestroyedNotification:
                if let wid = SkyLightBridge.windowID(for: element) {
                    os_unfair_lock_lock(&self.lock)
                    self.entriesByWid.removeValue(forKey: wid)
                    os_unfair_lock_unlock(&self.lock)
                    self.notifyUpdated()
                } else {
                    self.reconcileWithWindowServer()
                }

            case kAXWindowMiniaturizedNotification:
                if let wid = SkyLightBridge.windowID(for: element) {
                    os_unfair_lock_lock(&self.lock)
                    self.entriesByWid[wid]?.isMinimized = true
                    os_unfair_lock_unlock(&self.lock)
                    self.notifyUpdated()
                }

            case kAXWindowDeminiaturizedNotification:
                if let wid = SkyLightBridge.windowID(for: element) {
                    os_unfair_lock_lock(&self.lock)
                    if let entry = self.entriesByWid[wid] {
                        entry.isMinimized = false
                        self.mruCounter &+= 1
                        entry.mruSeq = self.mruCounter
                    }
                    os_unfair_lock_unlock(&self.lock)
                    self.notifyUpdated()
                }

            case kAXTitleChangedNotification:
                if let wid = SkyLightBridge.windowID(for: element),
                   let newTitle = Self.readAXTitle(element)
                {
                    os_unfair_lock_lock(&self.lock)
                    self.entriesByWid[wid]?.title = newTitle
                    os_unfair_lock_unlock(&self.lock)
                    self.notifyUpdated()
                }

            default:
                break
            }
        }
    }

    // MARK: - NSWorkspace Notifications

    private func subscribeWorkspaceNotifications() {
        let nc = NSWorkspace.shared.notificationCenter

        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            guard pid != self?.myPid, app.activationPolicy == .regular else { return }
            self?.cacheAppMetadata(app)
            self?.axQueue.async {
                self?.refreshFocusedWindow(for: pid)
            }
        }

        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: nil) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            guard app.activationPolicy == .regular, app.processIdentifier != self?.myPid else { return }
            self?.cacheAppMetadata(app)
            self?.attachAXObserver(for: app.processIdentifier)
            self?.axQueue.asyncAfter(deadline: .now() + 0.3) {
                self?.refreshAppWindows(pid: app.processIdentifier)
            }
        }

        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            self?.detachAXObserver(for: pid)
            self?.axQueue.async {
                self?.removeAllWindows(for: pid)
            }
        }

        nc.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: nil) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            self?.axQueue.async {
                self?.setAppHidden(pid: pid, hidden: true)
            }
        }

        nc.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: nil) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            self?.axQueue.async {
                self?.setAppHidden(pid: pid, hidden: false)
                self?.refreshAppWindows(pid: pid)
            }
        }

        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.axQueue.async {
                self?.reconcileWithWindowServer()
                // Also sweep AX titles for the newly active space
                if let frontApp = NSWorkspace.shared.frontmostApplication,
                   frontApp.activationPolicy == .regular,
                   frontApp.processIdentifier != self?.myPid
                {
                    self?.refreshFocusedWindow(for: frontApp.processIdentifier)
                }
            }
        }
    }

    // MARK: - Window Discovery & Reconciliation

    private func cacheAppMetadata(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        let name = app.localizedName ?? "App"
        let bundleID = app.bundleIdentifier
        let isRegular = (app.activationPolicy == .regular)
        let isHidden = app.isHidden

        var preRenderedIcon: NSImage?
        if isRegular {
            os_unfair_lock_lock(&lock)
            let existing = iconCacheByPid[pid]
            os_unfair_lock_unlock(&lock)

            if existing == nil, let rawIcon = app.icon {
                let scaled = Self.prerenderIcon(rawIcon, size: 22)
                preRenderedIcon = scaled
            }
        }

        os_unfair_lock_lock(&lock)
        appMetaByPid[pid] = (name: name, bundleID: bundleID, isRegular: isRegular, isHidden: isHidden)
        if let icon = preRenderedIcon {
            iconCacheByPid[pid] = icon
        }
        os_unfair_lock_unlock(&lock)
    }

    private func fullRefresh(isInitialSeed: Bool) {
        let apps = NSWorkspace.shared.runningApplications
        var regularPids: Set<pid_t> = []

        for app in apps {
            let pid = app.processIdentifier
            guard pid != myPid else { continue }
            cacheAppMetadata(app)
            if app.activationPolicy == .regular {
                regularPids.insert(pid)
                attachAXObserver(for: pid)
            }
        }

        // 1. Fast WindowServer enumeration (all Spaces + z-order!)
        reconcileWithWindowServer(isInitialSeed: isInitialSeed)

        // 2. Pull AX metadata (titles, minimized state, AXUIElement handles) for current-space windows
        if AXIsProcessTrusted() {
            for pid in regularPids {
                refreshAppWindows(pid: pid)
            }
        }

        // 3. Ensure frontmost app's focused window is strictly at top of MRU
        if let frontApp = NSWorkspace.shared.frontmostApplication,
           frontApp.activationPolicy == .regular,
           frontApp.processIdentifier != myPid
        {
            refreshFocusedWindow(for: frontApp.processIdentifier)
        }
    }

    /// Reconciles our RAM cache with SkyLight's authoritative WindowServer list across ALL Spaces.
    /// Runs in ~0.5-1.5ms total (zero AX IPC!).
    private func reconcileWithWindowServer(isInitialSeed: Bool = false) {
        let spaceSnapshot = SkyLightBridge.querySpacesAndWindows()

        // Refresh regular app metadata snapshot
        let runningApps = NSWorkspace.shared.runningApplications
        var regularPids: Set<pid_t> = []
        for app in runningApps {
            if app.activationPolicy == .regular && app.processIdentifier != myPid {
                regularPids.insert(app.processIdentifier)
                cacheAppMetadata(app)
            }
        }

        // Query on-screen windows first for exact front-to-back z-order
        let onScreenList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var zOrderRank: [CGWindowID: Int] = [:]
        for (idx, info) in onScreenList.enumerated() {
            if let widNum = info[kCGWindowNumber as String] as? UInt32 {
                zOrderRank[CGWindowID(widNum)] = idx
            }
        }

        // Query ALL windows across all Spaces & minimized
        let allList = (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []

        var liveWids: Set<CGWindowID> = []
        var missingCrossSpaceByPid: [pid_t: Set<CGWindowID>] = [:]

        os_unfair_lock_lock(&lock)
        cachedSpaceSnapshot = spaceSnapshot

        for info in allList {
            guard let widNum = info[kCGWindowNumber as String] as? UInt32,
                  let pidNum = info[kCGWindowOwnerPID as String] as? Int32,
                  let layer = info[kCGWindowLayer as String] as? Int32
            else { continue }

            let wid = CGWindowID(widNum)
            let pid = pid_t(pidNum)

            // Only normal-layer windows of regular user applications
            guard layer == 0, regularPids.contains(pid) else { continue }

            // Filter tiny invisible helper/proxy windows
            var bounds = CGRect.zero
            if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary {
                CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds)
            }
            let isOnScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            let spaceID = spaceSnapshot.windowToSpaceID[wid] ?? 0
            let spaceIndex = spaceSnapshot.spaceIDToIndex[spaceID]
            let isFullscreenSpace = spaceSnapshot.fullscreenSpaceIDs.contains(spaceID)
            let isOnCurrentSpace = spaceSnapshot.activeSpaceIDs.contains(spaceID) || isOnScreen

            // Skip completely invisible zero-alpha overlays or tiny ghost windows
            if alpha <= 0.01 && isOnScreen { continue }
            if bounds.width < 80 || bounds.height < 40 {
                // Only keep if already known as a real minimized window
                if entriesByWid[wid] == nil { continue }
            }

            // Skip windows that aren't on any managed space and aren't on-screen (e.g., offscreen backing buffers)
            if spaceID == 0 && !isOnScreen {
                // Keep if we already discovered it via AX (e.g., minimized/hidden window)
                if entriesByWid[wid] == nil { continue }
            }

            liveWids.insert(wid)

            let meta = appMetaByPid[pid]
            let appName = meta?.name ?? (info[kCGWindowOwnerName as String] as? String) ?? "App"
            let icon = iconCacheByPid[pid]
            let cgTitle = (info[kCGWindowName as String] as? String) ?? ""

            if let existing = entriesByWid[wid] {
                existing.spaceID = spaceID
                existing.spaceIndex = spaceIndex
                existing.isFullscreenSpace = isFullscreenSpace
                existing.isOnCurrentSpace = isOnCurrentSpace
                existing.isHidden = meta?.isHidden ?? existing.isHidden
                if existing.icon == nil { existing.icon = icon }
                if existing.title.isEmpty && !cgTitle.isEmpty {
                    existing.title = cgTitle
                }
                if existing.axElement == nil && !isOnCurrentSpace && !probedCrossSpaceWids.contains(wid) {
                    missingCrossSpaceByPid[pid, default: []].insert(wid)
                }
            } else {
                // Compute initial MRU sequence
                let seq: UInt64
                if isInitialSeed {
                    if let rank = zOrderRank[wid] {
                        seq = UInt64(100_000 - min(rank, 50_000))
                    } else {
                        seq = 1000
                    }
                    if seq >= mruCounter { mruCounter = seq + 1 }
                } else {
                    mruCounter &+= 1
                    seq = mruCounter
                }

                let isMinimized = !isOnScreen && isOnCurrentSpace && !(meta?.isHidden ?? false)

                let entry = WindowEntry(
                    wid: wid,
                    pid: pid,
                    appName: appName,
                    bundleIdentifier: meta?.bundleID,
                    title: cgTitle,
                    icon: icon,
                    axElement: nil,
                    isMinimized: isMinimized,
                    isHidden: meta?.isHidden ?? false,
                    spaceID: spaceID,
                    spaceIndex: spaceIndex,
                    isFullscreenSpace: isFullscreenSpace,
                    isOnCurrentSpace: isOnCurrentSpace,
                    mruSeq: seq
                )
                entriesByWid[wid] = entry

                if !isOnCurrentSpace && !probedCrossSpaceWids.contains(wid) {
                    missingCrossSpaceByPid[pid, default: []].insert(wid)
                }
            }
        }

        // Prune closed windows (keep entries that still belong to hidden apps or live wids)
        let deadWids = entriesByWid.keys.filter { wid in
            if liveWids.contains(wid) { return false }
            if let entry = entriesByWid[wid], !regularPids.contains(entry.pid) { return true }
            return true
        }
        for wid in deadWids {
            entriesByWid.removeValue(forKey: wid)
            probedCrossSpaceWids.remove(wid)
        }
        os_unfair_lock_unlock(&lock)

        // Kick off background remote-token discovery for cross-Space windows without AX handles
        if AXIsProcessTrusted() && !missingCrossSpaceByPid.isEmpty {
            for (pid, wids) in missingCrossSpaceByPid {
                os_unfair_lock_lock(&lock)
                probedCrossSpaceWids.formUnion(wids)
                os_unfair_lock_unlock(&lock)

                remoteProbeQueue.async { [weak self] in
                    self?.probeCrossSpaceWindows(pid: pid, targetWids: wids)
                }
            }
        }

        notifyUpdated()
    }

    private func probeCrossSpaceWindows(pid: pid_t, targetWids: Set<CGWindowID>) {
        let discovered = AXRemoteToken.discoverWindows(pid: pid, targetWids: targetWids)
        guard !discovered.isEmpty else { return }

        var changed = false
        for (wid, axEl) in discovered {
            AXUIElementSetMessagingTimeout(axEl, 0.25)
            let title = Self.readAXTitle(axEl) ?? ""
            let isMin = Self.readAXBool(axEl, attr: kAXMinimizedAttribute as CFString) ?? false

            os_unfair_lock_lock(&lock)
            if let entry = entriesByWid[wid] {
                entry.axElement = axEl
                if !title.isEmpty { entry.title = title }
                entry.isMinimized = isMin
                changed = true
            }
            os_unfair_lock_unlock(&lock)
        }

        if changed {
            notifyUpdated()
        }
    }

    private func refreshAppWindows(pid: pid_t) {
        guard AXIsProcessTrusted(), pid != myPid else { return }

        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement]
        else { return }

        for winEl in axWindows {
            AXUIElementSetMessagingTimeout(winEl, 0.25)
            guard let wid = SkyLightBridge.windowID(for: winEl) else { continue }
            upsertAXWindow(element: winEl, wid: wid, pid: pid, promoteToFront: false)
        }
    }

    private func refreshFocusedWindow(for pid: pid_t) {
        guard AXIsProcessTrusted(), pid != myPid else { return }

        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)

        var focusedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusedRef)
        if err == .success, let ref = focusedRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            let winEl = unsafeBitCast(ref, to: AXUIElement.self)
            AXUIElementSetMessagingTimeout(winEl, 0.25)
            if let wid = SkyLightBridge.windowID(for: winEl) {
                upsertAXWindow(element: winEl, wid: wid, pid: pid, promoteToFront: true)
                return
            }
        }

        // Fallback: promote highest-MRU window belonging to this pid
        os_unfair_lock_lock(&lock)
        if let best = entriesByWid.values.filter({ $0.pid == pid }).max(by: { $0.mruSeq < $1.mruSeq }) {
            mruCounter &+= 1
            best.mruSeq = mruCounter
        }
        os_unfair_lock_unlock(&lock)
    }

    private func upsertAXWindow(element: AXUIElement, wid: CGWindowID, pid: pid_t, promoteToFront: Bool) {
        // Filter out non-standard floating/system helper windows
        if let subrole = Self.readAXString(element, attr: kAXSubroleAttribute as CFString) {
            if subrole == (kAXFloatingWindowSubrole as String)
                || subrole == (kAXSystemFloatingWindowSubrole as String)
                || subrole == "AXSystemDialog"
            {
                os_unfair_lock_lock(&lock)
                entriesByWid.removeValue(forKey: wid)
                os_unfair_lock_unlock(&lock)
                return
            }
        }

        let title = Self.readAXTitle(element) ?? ""
        let isMinimized = Self.readAXBool(element, attr: kAXMinimizedAttribute as CFString) ?? false

        // Check level via SkyLight (fast, avoids listing popovers/tooltips)
        if let level = SkyLightBridge.windowLevel(for: wid), level != 0 {
            os_unfair_lock_lock(&lock)
            entriesByWid.removeValue(forKey: wid)
            os_unfair_lock_unlock(&lock)
            return
        }

        // Check size unless minimized
        if !isMinimized, let bounds = SkyLightBridge.windowBounds(for: wid) {
            if bounds.width < 80 || bounds.height < 40 {
                return
            }
        }

        let spaceID = SkyLightBridge.spaceID(for: wid) ?? 0

        os_unfair_lock_lock(&lock)
        let meta = appMetaByPid[pid]
        guard meta?.isRegular ?? false else {
            os_unfair_lock_unlock(&lock)
            return
        }

        let spaceIndex = cachedSpaceSnapshot.spaceIDToIndex[spaceID]
        let isFullscreenSpace = cachedSpaceSnapshot.fullscreenSpaceIDs.contains(spaceID)
        let isOnCurrentSpace = spaceID == 0 || cachedSpaceSnapshot.activeSpaceIDs.contains(spaceID)

        if let existing = entriesByWid[wid] {
            existing.axElement = element
            if !title.isEmpty { existing.title = title }
            existing.isMinimized = isMinimized
            if spaceID != 0 {
                existing.spaceID = spaceID
                existing.spaceIndex = spaceIndex
                existing.isFullscreenSpace = isFullscreenSpace
                existing.isOnCurrentSpace = isOnCurrentSpace
            }
            if promoteToFront {
                mruCounter &+= 1
                existing.mruSeq = mruCounter
            }
        } else {
            mruCounter &+= 1
            let entry = WindowEntry(
                wid: wid,
                pid: pid,
                appName: meta?.name ?? "App",
                bundleIdentifier: meta?.bundleID,
                title: title,
                icon: iconCacheByPid[pid],
                axElement: element,
                isMinimized: isMinimized,
                isHidden: meta?.isHidden ?? false,
                spaceID: spaceID,
                spaceIndex: spaceIndex,
                isFullscreenSpace: isFullscreenSpace,
                isOnCurrentSpace: isOnCurrentSpace,
                mruSeq: mruCounter
            )
            entriesByWid[wid] = entry
        }
        os_unfair_lock_unlock(&lock)

        notifyUpdated()
    }

    private func removeAllWindows(for pid: pid_t) {
        os_unfair_lock_lock(&lock)
        let wids = entriesByWid.values.filter { $0.pid == pid }.map(\.wid)
        for wid in wids {
            entriesByWid.removeValue(forKey: wid)
            probedCrossSpaceWids.remove(wid)
        }
        iconCacheByPid.removeValue(forKey: pid)
        appMetaByPid.removeValue(forKey: pid)
        os_unfair_lock_unlock(&lock)
        notifyUpdated()
    }

    private func setAppHidden(pid: pid_t, hidden: Bool) {
        os_unfair_lock_lock(&lock)
        if var meta = appMetaByPid[pid] {
            meta.isHidden = hidden
            appMetaByPid[pid] = meta
        }
        for entry in entriesByWid.values where entry.pid == pid {
            entry.isHidden = hidden
        }
        os_unfair_lock_unlock(&lock)
        notifyUpdated()
    }

    private func notifyUpdated() {
        guard let cb = onWindowsUpdated else { return }
        DispatchQueue.main.async {
            cb()
        }
    }

    // MARK: - AX Helpers & Icon Pre-Rendering

    private static func readAXTitle(_ element: AXUIElement) -> String? {
        readAXString(element, attr: kAXTitleAttribute as CFString)
    }

    private static func readAXString(_ element: AXUIElement, attr: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success else { return nil }
        return value as? String
    }

    private static func readAXBool(_ element: AXUIElement, attr: CFString) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success else { return nil }
        if let num = value as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    private static func prerenderIcon(_ image: NSImage, size: CGFloat) -> NSImage {
        let scale: CGFloat = 2.0
        let pixelSize = Int(size * scale)
        var rect = NSRect(origin: .zero, size: NSSize(width: pixelSize, height: pixelSize))
        guard let cgSource = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            image.size = NSSize(width: size, height: size)
            return image
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return image
        }

        ctx.interpolationQuality = .high
        ctx.draw(cgSource, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        guard let rendered = ctx.makeImage() else { return image }
        return NSImage(cgImage: rendered, size: NSSize(width: size, height: size))
    }
}

/// C-compatible AXObserver callback invoked on `WindowTracker`'s dedicated background RunLoop thread.
private func axObserverCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon = refcon else { return }
    let tracker = Unmanaged<WindowTracker>.fromOpaque(refcon).takeUnretainedValue()
    tracker.handleAXNotification(element: element, notification: notification as String)
}
