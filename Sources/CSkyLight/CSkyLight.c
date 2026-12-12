#include "CSkyLight.h"
#include <dlfcn.h>
#include <pthread.h>
#include <string.h>

typedef int (*SLSMainConnectionIDFn)(void);
typedef OSStatus (*GetProcessForPIDFn)(pid_t pid, ProcessSerialNumber *psn);
typedef CGError (*SLPSSetFrontProcessWithOptionsFn)(ProcessSerialNumber *psn, uint32_t wid, uint32_t mode);
typedef CGError (*SLPSPostEventRecordToFn)(ProcessSerialNumber *psn, uint8_t *bytes);
typedef CFArrayRef (*SLSCopyManagedDisplaySpacesFn)(int cid);
typedef CFArrayRef (*SLSCopyWindowsWithOptionsAndTagsFn)(
    int cid,
    uint32_t owner,
    CFArrayRef spaces,
    uint32_t options,
    uint64_t *setTags,
    uint64_t *clearTags
);
typedef CFArrayRef (*SLSCopySpacesForWindowsFn)(int cid, int selector, CFArrayRef windowIDs);
typedef CGError (*SLSGetWindowLevelFn)(int cid, uint32_t wid, int32_t *outLevel);
typedef CGError (*SLSGetWindowBoundsFn)(int cid, uint32_t wid, CGRect *outBounds);
typedef CGError (*SLSGetWindowOwnerFn)(int cid, uint32_t wid, int *outOwnerCid);
typedef CGError (*SLSConnectionGetPIDFn)(int cid, pid_t *outPid);
typedef CGError (*SLSOrderWindowFn)(int cid, uint32_t wid, int mode, uint32_t relativeToWid);
typedef AXError (*AXUIElementGetWindowFn)(AXUIElementRef element, CGWindowID *outWid);
typedef AXUIElementRef (*AXUIElementCreateWithRemoteTokenFn)(CFDataRef token);

static pthread_once_t g_init_once = PTHREAD_ONCE_INIT;
static bool g_initialized = false;

static SLSMainConnectionIDFn fn_SLSMainConnectionID = NULL;
static GetProcessForPIDFn fn_GetProcessForPID = NULL;
static SLPSSetFrontProcessWithOptionsFn fn_SLPSSetFrontProcessWithOptions = NULL;
static SLPSPostEventRecordToFn fn_SLPSPostEventRecordTo = NULL;
static SLSCopyManagedDisplaySpacesFn fn_SLSCopyManagedDisplaySpaces = NULL;
static SLSCopyWindowsWithOptionsAndTagsFn fn_SLSCopyWindowsWithOptionsAndTags = NULL;
static SLSCopySpacesForWindowsFn fn_SLSCopySpacesForWindows = NULL;
static SLSGetWindowLevelFn fn_SLSGetWindowLevel = NULL;
static SLSGetWindowBoundsFn fn_SLSGetWindowBounds = NULL;
static SLSGetWindowOwnerFn fn_SLSGetWindowOwner = NULL;
static SLSConnectionGetPIDFn fn_SLSConnectionGetPID = NULL;
static SLSOrderWindowFn fn_SLSOrderWindow = NULL;
static AXUIElementGetWindowFn fn_AXUIElementGetWindow = NULL;
static AXUIElementCreateWithRemoteTokenFn fn_AXUIElementCreateWithRemoteToken = NULL;

static void do_init_skylight(void) {
    void *skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    void *appServices = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY);

    if (skylight) {
        fn_SLSMainConnectionID = (SLSMainConnectionIDFn)dlsym(skylight, "SLSMainConnectionID");
        fn_SLPSSetFrontProcessWithOptions = (SLPSSetFrontProcessWithOptionsFn)dlsym(skylight, "_SLPSSetFrontProcessWithOptions");
        fn_SLPSPostEventRecordTo = (SLPSPostEventRecordToFn)dlsym(skylight, "SLPSPostEventRecordTo");
        fn_SLSCopyManagedDisplaySpaces = (SLSCopyManagedDisplaySpacesFn)dlsym(skylight, "SLSCopyManagedDisplaySpaces");
        fn_SLSCopyWindowsWithOptionsAndTags = (SLSCopyWindowsWithOptionsAndTagsFn)dlsym(skylight, "SLSCopyWindowsWithOptionsAndTags");
        fn_SLSCopySpacesForWindows = (SLSCopySpacesForWindowsFn)dlsym(skylight, "SLSCopySpacesForWindows");
        fn_SLSGetWindowLevel = (SLSGetWindowLevelFn)dlsym(skylight, "SLSGetWindowLevel");
        fn_SLSGetWindowBounds = (SLSGetWindowBoundsFn)dlsym(skylight, "SLSGetWindowBounds");
        fn_SLSGetWindowOwner = (SLSGetWindowOwnerFn)dlsym(skylight, "SLSGetWindowOwner");
        fn_SLSConnectionGetPID = (SLSConnectionGetPIDFn)dlsym(skylight, "SLSConnectionGetPID");
        fn_SLSOrderWindow = (SLSOrderWindowFn)dlsym(skylight, "SLSOrderWindow");
    }

    if (appServices) {
        fn_GetProcessForPID = (GetProcessForPIDFn)dlsym(appServices, "GetProcessForPID");
        fn_AXUIElementGetWindow = (AXUIElementGetWindowFn)dlsym(appServices, "_AXUIElementGetWindow");
        fn_AXUIElementCreateWithRemoteToken = (AXUIElementCreateWithRemoteTokenFn)dlsym(appServices, "_AXUIElementCreateWithRemoteToken");
    }

    g_initialized = (fn_SLSMainConnectionID != NULL &&
                     fn_GetProcessForPID != NULL &&
                     fn_SLPSSetFrontProcessWithOptions != NULL &&
                     fn_SLPSPostEventRecordTo != NULL);
}

bool cs_init_skylight(void) {
    pthread_once(&g_init_once, do_init_skylight);
    return g_initialized;
}

int cs_main_connection_id(void) {
    cs_init_skylight();
    if (!fn_SLSMainConnectionID) return 0;
    return fn_SLSMainConnectionID();
}

static bool focus_window_with_mode(pid_t pid, uint32_t wid, uint32_t mode) {
    cs_init_skylight();
    if (!fn_GetProcessForPID || !fn_SLPSSetFrontProcessWithOptions || !fn_SLPSPostEventRecordTo) {
        return false;
    }

    ProcessSerialNumber psn = {0, 0};
    if (fn_GetProcessForPID(pid, &psn) != noErr) {
        return false;
    }

    CGError err = fn_SLPSSetFrontProcessWithOptions(&psn, wid, mode);
    if (err != kCGErrorSuccess) {
        return false;
    }

    // Send synthetic SkyLight key-window focus events so the specific window
    // immediately becomes the active key window inside the target process.
    uint8_t bytes[0xf8];
    memset(bytes, 0, sizeof(bytes));
    bytes[0x04] = 0xf8;
    bytes[0x3a] = 0x10;
    memcpy(bytes + 0x3c, &wid, sizeof(uint32_t));
    memset(bytes + 0x20, 0xff, 0x10);

    bytes[0x08] = 0x01;
    fn_SLPSPostEventRecordTo(&psn, bytes);

    bytes[0x08] = 0x02;
    fn_SLPSPostEventRecordTo(&psn, bytes);

    return true;
}

bool cs_focus_window_fast(pid_t pid, uint32_t wid) {
    // 0x200 = kCPSUserGenerated: activates process without raising sibling windows.
    return focus_window_with_mode(pid, wid, 0x200);
}

bool cs_focus_window_all_fallback(pid_t pid, uint32_t wid) {
    // 0x100 = kCPSAllWindows: raises app windows when no AXUIElement handle is available.
    return focus_window_with_mode(pid, wid, 0x100);
}

CFArrayRef _Nullable cs_copy_managed_display_spaces(void) {
    cs_init_skylight();
    if (!fn_SLSCopyManagedDisplaySpaces || !fn_SLSMainConnectionID) return NULL;
    return fn_SLSCopyManagedDisplaySpaces(fn_SLSMainConnectionID());
}

CFArrayRef _Nullable cs_copy_windows_for_spaces(CFArrayRef _Nonnull spaces, uint32_t options) {
    cs_init_skylight();
    if (!fn_SLSCopyWindowsWithOptionsAndTags || !fn_SLSMainConnectionID) return NULL;
    uint64_t setTags = 0;
    uint64_t clearTags = 0;
    return fn_SLSCopyWindowsWithOptionsAndTags(
        fn_SLSMainConnectionID(),
        0,
        spaces,
        options,
        &setTags,
        &clearTags
    );
}

CFArrayRef _Nullable cs_copy_spaces_for_window(uint32_t wid, int selector) {
    cs_init_skylight();
    if (!fn_SLSCopySpacesForWindows || !fn_SLSMainConnectionID) return NULL;
    CFNumberRef widNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &wid);
    if (!widNum) return NULL;
    const void *values[1] = { widNum };
    CFArrayRef arr = CFArrayCreate(kCFAllocatorDefault, values, 1, &kCFTypeArrayCallBacks);
    CFRelease(widNum);
    if (!arr) return NULL;
    CFArrayRef result = fn_SLSCopySpacesForWindows(fn_SLSMainConnectionID(), selector, arr);
    CFRelease(arr);
    return result;
}

bool cs_get_window_level(uint32_t wid, int32_t * _Nonnull outLevel) {
    cs_init_skylight();
    if (!fn_SLSGetWindowLevel || !fn_SLSMainConnectionID) return false;
    return fn_SLSGetWindowLevel(fn_SLSMainConnectionID(), wid, outLevel) == kCGErrorSuccess;
}

bool cs_get_window_bounds(uint32_t wid, CGRect * _Nonnull outBounds) {
    cs_init_skylight();
    if (!fn_SLSGetWindowBounds || !fn_SLSMainConnectionID) return false;
    return fn_SLSGetWindowBounds(fn_SLSMainConnectionID(), wid, outBounds) == kCGErrorSuccess;
}

bool cs_get_window_pid(uint32_t wid, pid_t * _Nonnull outPid) {
    cs_init_skylight();
    if (!fn_SLSGetWindowOwner || !fn_SLSConnectionGetPID || !fn_SLSMainConnectionID) return false;
    int ownerCid = 0;
    if (fn_SLSGetWindowOwner(fn_SLSMainConnectionID(), wid, &ownerCid) != kCGErrorSuccess) {
        return false;
    }
    return fn_SLSConnectionGetPID(ownerCid, outPid) == kCGErrorSuccess;
}

AXError cs_ax_element_get_window(AXUIElementRef _Nonnull element, CGWindowID * _Nonnull outWid) {
    cs_init_skylight();
    if (!fn_AXUIElementGetWindow) return kAXErrorFailure;
    return fn_AXUIElementGetWindow(element, outWid);
}

AXUIElementRef _Nullable cs_ax_element_create_with_remote_token(CFDataRef _Nonnull token) {
    cs_init_skylight();
    if (!fn_AXUIElementCreateWithRemoteToken) return NULL;
    return fn_AXUIElementCreateWithRemoteToken(token);
}

bool cs_order_window_above_all(uint32_t wid) {
    cs_init_skylight();
    if (!fn_SLSOrderWindow || !fn_SLSMainConnectionID) return false;
    // mode = 1 (kCGSOrderAbove), relativeToWid = 0 (top of its level)
    return fn_SLSOrderWindow(fn_SLSMainConnectionID(), wid, 1, 0) == kCGErrorSuccess;
}
