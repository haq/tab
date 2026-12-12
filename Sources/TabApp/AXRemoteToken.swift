import ApplicationServices
import CSkyLight
import Foundation

/// Uses macOS's private `_AXUIElementCreateWithRemoteToken` to obtain `AXUIElement` handles
/// for windows located on non-active Spaces (which `kAXWindowsAttribute` normally hides).
/// Always called asynchronously on a background queue — NEVER on the hotkey hot path.
enum AXRemoteToken {
    /// Magic 4-byte Cocoa AX marker (`'coco'` = 0x636f636f)
    private static let axTokenMagic: Int32 = 0x636f636f

    /// Probes remote AX element IDs for `pid` to find `AXUIElement`s corresponding to `targetWids`.
    /// Stops early as soon as every requested `CGWindowID` is matched.
    static func discoverWindows(
        pid: pid_t,
        targetWids: Set<CGWindowID>,
        maxElementID: UInt64 = 2500
    ) -> [CGWindowID: AXUIElement] {
        guard !targetWids.isEmpty else { return [:] }

        var remaining = targetWids
        var found: [CGWindowID: AXUIElement] = [:]

        // 20-byte serialized remote AXUIElement token:
        // [0..3]   pid (Int32)
        // [4..7]   0 (Int32)
        // [8..11]  0x636f636f ('coco')
        // [12..19] elementID (UInt64)
        var tokenBytes = [UInt8](repeating: 0, count: 20)
        var pidVal = pid
        var zeroVal: Int32 = 0
        var magicVal = axTokenMagic

        memcpy(&tokenBytes[0], &pidVal, 4)
        memcpy(&tokenBytes[4], &zeroVal, 4)
        memcpy(&tokenBytes[8], &magicVal, 4)

        let deadline = HighResClock.now()

        for elementID in UInt64(0)..<maxElementID {
            if remaining.isEmpty { break }

            // Safety cap: never spend more than 120ms probing a single misbehaving app
            if elementID & 0x3f == 0 && HighResClock.elapsedMs(since: deadline) > 120.0 {
                break
            }

            var idVal = elementID
            memcpy(&tokenBytes[12], &idVal, 8)

            let cfData = tokenBytes.withUnsafeBytes { rawBuf -> CFData? in
                guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return nil
                }
                return CFDataCreate(kCFAllocatorDefault, base, 20)
            }
            guard let data = cfData else { continue }

            guard let axEl = cs_ax_element_create_with_remote_token(data)?.takeRetainedValue() else {
                continue
            }

            if let wid = SkyLightBridge.windowID(for: axEl), remaining.contains(wid) {
                // Confirm it's actually a window element (not a child widget with the same wid)
                var roleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(axEl, kAXRoleAttribute as CFString, &roleRef) == .success,
                   let role = roleRef as? String,
                   role == (kAXWindowRole as String)
                {
                    found[wid] = axEl
                    remaining.remove(wid)
                }
            }
        }

        return found
    }
}
