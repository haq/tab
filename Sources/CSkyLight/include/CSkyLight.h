#ifndef CSKYLIGHT_H
#define CSKYLIGHT_H

#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Initializes all dynamically loaded SkyLight and private ApplicationServices symbols.
/// Safe to call multiple times; returns true if core focus symbols were resolved.
bool cs_init_skylight(void);

/// Returns the main SkyLight connection ID.
int cs_main_connection_id(void);

/// Hyper-fast single-window focus using private SkyLight APIs:
/// 1. _SLPSSetFrontProcessWithOptions(&psn, wid, 0x200) -> activates process for ONLY this window
/// 2. SLPSPostEventRecordTo(&psn, packet 0x01 & 0x02) -> makes this window key
/// Must be paired with AXUIElementPerformAction(axEl, kAXRaiseAction) to raise z-order.
bool cs_focus_window_fast(pid_t pid, uint32_t wid);

/// Fallback SkyLight focus with kCPSAllWindows (0x100) when no AXUIElement handle exists.
bool cs_focus_window_all_fallback(pid_t pid, uint32_t wid);

/// Returns array of display space dictionaries from SLSCopyManagedDisplaySpaces.
/// Caller must CFRelease the returned array if non-NULL.
CFArrayRef _Nullable cs_copy_managed_display_spaces(void);

/// Returns array of CGWindowIDs (CFNumber) for the given space IDs.
/// options: 0x2 (on-screen/normal) or 0x7 (include offscreen/minimized).
/// Caller must CFRelease the returned array if non-NULL.
CFArrayRef _Nullable cs_copy_windows_for_spaces(CFArrayRef _Nonnull spaces, uint32_t options);

/// Returns array of Space IDs (CFNumber uint64) that contain the given window ID.
/// selector: 0x7 = all spaces (current + other).
/// Caller must CFRelease the returned array if non-NULL.
CFArrayRef _Nullable cs_copy_spaces_for_window(uint32_t wid, int selector);

/// Gets window level for a CGWindowID.
bool cs_get_window_level(uint32_t wid, int32_t * _Nonnull outLevel);

/// Gets window bounds for a CGWindowID.
bool cs_get_window_bounds(uint32_t wid, CGRect * _Nonnull outBounds);

/// Gets owning PID for a CGWindowID via SLSGetWindowOwner + SLSConnectionGetPID.
bool cs_get_window_pid(uint32_t wid, pid_t * _Nonnull outPid);

/// Gets the CGWindowID associated with an AXUIElementRef.
AXError cs_ax_element_get_window(AXUIElementRef _Nonnull element, CGWindowID * _Nonnull outWid);

/// Creates an AXUIElementRef from a serialized 20-byte remote token (cross-Space discovery).
/// Caller must CFRelease the returned element if non-NULL.
AXUIElementRef _Nullable cs_ax_element_create_with_remote_token(CFDataRef _Nonnull token);

/// Sets a window's level directly or reorders it above everything without animation.
bool cs_order_window_above_all(uint32_t wid);

#ifdef __cplusplus
}
#endif

#endif /* CSKYLIGHT_H */
