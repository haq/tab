import AppKit
import ApplicationServices
import Foundation

/// Represents a single switchable window cached in RAM for sub-millisecond access.
final class WindowEntry: @unchecked Sendable {
    let wid: CGWindowID
    let pid: pid_t
    let appName: String
    let bundleIdentifier: String?
    var title: String
    var icon: NSImage?
    var axElement: AXUIElement?
    var isMinimized: Bool
    var isHidden: Bool
    var spaceID: UInt64
    var spaceIndex: Int? // 1-based user desktop space number, nil if unknown
    var isFullscreenSpace: Bool
    var isOnCurrentSpace: Bool
    var mruSeq: UInt64

    init(
        wid: CGWindowID,
        pid: pid_t,
        appName: String,
        bundleIdentifier: String?,
        title: String,
        icon: NSImage?,
        axElement: AXUIElement?,
        isMinimized: Bool,
        isHidden: Bool,
        spaceID: UInt64,
        spaceIndex: Int?,
        isFullscreenSpace: Bool = false,
        isOnCurrentSpace: Bool,
        mruSeq: UInt64
    ) {
        self.wid = wid
        self.pid = pid
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.title = title
        self.icon = icon
        self.axElement = axElement
        self.isMinimized = isMinimized
        self.isHidden = isHidden
        self.spaceID = spaceID
        self.spaceIndex = spaceIndex
        self.isFullscreenSpace = isFullscreenSpace
        self.isOnCurrentSpace = isOnCurrentSpace
        self.mruSeq = mruSeq
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? appName : trimmed
    }
}

/// Immutable value snapshot passed to the UI so rendering never touches shared mutable state.
struct WindowRowSnapshot {
    let wid: CGWindowID
    let pid: pid_t
    let title: String
    let appName: String
    let icon: NSImage?
    let isMinimized: Bool
    let isHidden: Bool
    let spaceIndex: Int?
    let isFullscreenSpace: Bool
    let isOnCurrentSpace: Bool
}

struct SpaceSnapshot {
    /// Maps raw SkyLight space ID -> 1-based display-ordered desktop space index
    let spaceIDToIndex: [UInt64: Int]
    /// Set of fullscreen space IDs (type == 4)
    let fullscreenSpaceIDs: Set<UInt64>
    /// Set of currently active space IDs across all displays
    let activeSpaceIDs: Set<UInt64>
    /// All space IDs in display order
    let orderedSpaceIDs: [UInt64]
    /// Maps CGWindowID -> Space ID (first matching space)
    let windowToSpaceID: [CGWindowID: UInt64]
}

struct TimingStats {
    var lastShowLatencyMs: Double = 0
    var lastFocusLatencyMs: Double = 0
    var totalSwitches: Int = 0
}

enum HighResClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    @inline(__always)
    static func now() -> UInt64 {
        mach_absolute_time()
    }

    @inline(__always)
    static func elapsedMs(since start: UInt64) -> Double {
        let diff = mach_absolute_time() &- start
        let nanos = Double(diff) * Double(timebase.numer) / Double(timebase.denom)
        return nanos / 1_000_000.0
    }
}
