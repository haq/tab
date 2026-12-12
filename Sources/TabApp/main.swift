import AppKit
import ApplicationServices
import Foundation

if CommandLine.arguments.contains("--bench") {
    let ok = SkyLightBridge.initialize()
    print("SkyLight initialized: \(ok)")
    print("AXIsProcessTrusted:   \(AXIsProcessTrusted())")

    let tSpaces = HighResClock.now()
    let spaces = SkyLightBridge.querySpacesAndWindows()
    let spacesMs = HighResClock.elapsedMs(since: tSpaces)
    print(String(format: "SkyLight Space/Window scan: %.3f ms (%d spaces, %d mapped windows)",
                 spacesMs, spaces.orderedSpaceIDs.count, spaces.windowToSpaceID.count))

    WindowTracker.shared.start()
    Thread.sleep(forTimeInterval: 0.35)

    // Measure 1000 hot-path MRU reads (what runs on Cmd+Tab press)
    let tRead = HighResClock.now()
    var lastSnapshot: [WindowRowSnapshot] = []
    for _ in 0..<1000 {
        lastSnapshot = WindowTracker.shared.getSortedSnapshot()
    }
    let avgReadUs = (HighResClock.elapsedMs(since: tRead) * 1000.0) / 1000.0
    print(String(format: "Hot-path MRU snapshot read: %.2f µs avg over 1000 calls (%d windows)",
                 avgReadUs, lastSnapshot.count))

    for (idx, w) in lastSnapshot.enumerated() {
        let spaceTag = w.isFullscreenSpace ? "FS" : (w.spaceIndex.map { "S\($0)" } ?? "?")
        let flags = [
            w.isOnCurrentSpace ? "cur" : "other",
            w.isMinimized ? "MIN" : nil,
            w.isHidden ? "HID" : nil,
        ].compactMap { $0 }.joined(separator: ",")
        print("  [\(idx)] wid=\(w.wid) [\(spaceTag) \(flags)] \(w.appName) — \(w.title)")
    }
    exit(0)
}

let app = NSApplication.shared
// Run as a pure menu bar utility with no Dock icon and no app menu bar takeover
app.setActivationPolicy(.accessory)

let delegate = AppDelegate()
app.delegate = delegate
app.run()
