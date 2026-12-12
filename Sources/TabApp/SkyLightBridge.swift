import AppKit
import ApplicationServices
import CSkyLight
import Foundation

/// Safe, zero-allocation-biased Swift wrapper over our dynamically loaded SkyLight C bridge.
enum SkyLightBridge {
    @discardableResult
    static func initialize() -> Bool {
        cs_init_skylight()
    }

    /// Hyper-fast single-window focus via SkyLight private APIs.
    /// Brings ONLY `wid` to the front (Windows Alt+Tab semantics) without raising sibling windows.
    @inline(__always)
    @discardableResult
    static func focusWindowFast(pid: pid_t, wid: CGWindowID) -> Bool {
        cs_focus_window_fast(pid, wid)
    }

    @inline(__always)
    @discardableResult
    static func focusWindowAllFallback(pid: pid_t, wid: CGWindowID) -> Bool {
        cs_focus_window_all_fallback(pid, wid)
    }

    /// Queries all managed spaces across all displays and maps every window ID to its Space.
    /// Executes in ~0.2-0.5ms via SkyLight WindowServer IPC without Screen Recording permission.
    static func querySpacesAndWindows() -> SpaceSnapshot {
        var spaceIDToIndex: [UInt64: Int] = [:]
        var fullscreenSpaceIDs: Set<UInt64> = []
        var activeSpaceIDs: Set<UInt64> = []
        var orderedSpaceIDs: [UInt64] = []
        var windowToSpaceID: [CGWindowID: UInt64] = [:]

        guard let cfDisplays = cs_copy_managed_display_spaces()?.takeRetainedValue() else {
            return SpaceSnapshot(
                spaceIDToIndex: [:],
                fullscreenSpaceIDs: [],
                activeSpaceIDs: [],
                orderedSpaceIDs: [],
                windowToSpaceID: [:]
            )
        }

        let displays = cfDisplays as NSArray
        var desktopCounter = 1

        for case let displayDict as NSDictionary in displays {
            if let currentSpace = displayDict["Current Space"] as? NSDictionary,
               let currentID = (currentSpace["id64"] as? NSNumber)?.uint64Value
                   ?? (currentSpace["ManagedSpaceID"] as? NSNumber)?.uint64Value
            {
                activeSpaceIDs.insert(currentID)
            }

            if let spaces = displayDict["Spaces"] as? [NSDictionary] {
                for spaceDict in spaces {
                    guard let spaceID = (spaceDict["id64"] as? NSNumber)?.uint64Value
                        ?? (spaceDict["ManagedSpaceID"] as? NSNumber)?.uint64Value
                    else { continue }

                    let spaceType = (spaceDict["type"] as? NSNumber)?.intValue ?? 0
                    orderedSpaceIDs.append(spaceID)
                    if spaceType == 4 {
                        fullscreenSpaceIDs.insert(spaceID)
                    } else {
                        spaceIDToIndex[spaceID] = desktopCounter
                        desktopCounter += 1
                    }

                    // Query all windows living on this specific space (options = 0x7 includes offscreen/minimized)
                    let spaceNum = NSNumber(value: spaceID)
                    let cfSpaceArr = [spaceNum] as CFArray
                    if let cfWids = cs_copy_windows_for_spaces(cfSpaceArr, 0x7)?.takeRetainedValue() {
                        let wids = cfWids as NSArray
                        for case let widNum as NSNumber in wids {
                            let wid = CGWindowID(widNum.uint32Value)
                            if windowToSpaceID[wid] == nil {
                                windowToSpaceID[wid] = spaceID
                            }
                        }
                    }
                }
            }
        }

        return SpaceSnapshot(
            spaceIDToIndex: spaceIDToIndex,
            fullscreenSpaceIDs: fullscreenSpaceIDs,
            activeSpaceIDs: activeSpaceIDs,
            orderedSpaceIDs: orderedSpaceIDs,
            windowToSpaceID: windowToSpaceID
        )
    }

    /// Queries which Space ID a single window currently belongs to.
    static func spaceID(for wid: CGWindowID) -> UInt64? {
        guard let cfSpaces = cs_copy_spaces_for_window(wid, 0x7)?.takeRetainedValue() else {
            return nil
        }
        let spaces = cfSpaces as NSArray
        if let first = spaces.firstObject as? NSNumber {
            return first.uint64Value
        }
        return nil
    }

    static func windowLevel(for wid: CGWindowID) -> Int32? {
        var level: Int32 = 0
        guard cs_get_window_level(wid, &level) else { return nil }
        return level
    }

    static func windowBounds(for wid: CGWindowID) -> CGRect? {
        var rect = CGRect.zero
        guard cs_get_window_bounds(wid, &rect) else { return nil }
        return rect
    }

    static func windowPID(for wid: CGWindowID) -> pid_t? {
        var pid: pid_t = 0
        guard cs_get_window_pid(wid, &pid) else { return nil }
        return pid
    }

    static func windowID(for axElement: AXUIElement) -> CGWindowID? {
        var wid: CGWindowID = 0
        let err = cs_ax_element_get_window(axElement, &wid)
        return (err == .success && wid != 0) ? wid : nil
    }

    @discardableResult
    static func orderWindowAboveAll(_ wid: CGWindowID) -> Bool {
        cs_order_window_above_all(wid)
    }
}
