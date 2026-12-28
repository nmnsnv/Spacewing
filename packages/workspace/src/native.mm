#include "native.h"
#include "drag.h"
#include "window_move.h"
#import <AppKit/AppKit.h>
#include <algorithm>
#include <charconv>
#include <cmath>
#include <dlfcn.h>
#include <set>
#include <sstream>
#include <sys/sysctl.h>

// Mission Control can briefly reorder windows on landing. Leave the held
// window visible even if the panel comes to the front for one frame.
@interface SpacewingCarryBackground : NSView
@property(nonatomic) NSRect opening;
@end
@implementation SpacewingCarryBackground
- (BOOL)isFlipped {
    return YES;
}
- (void)drawRect:(NSRect)rect {
    [NSColor.underPageBackgroundColor setFill];
    NSRectFill(rect);
    NSRectFillUsingOperation(self.opening, NSCompositingOperationClear);
}
@end

namespace spacewing::workspace {
namespace {
template <typename T> T symbol(const char *name) {
    static void *library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
                                  RTLD_LAZY | RTLD_GLOBAL);
    void *address = library ? dlsym(library, name) : nullptr;
    if (!address)
        address = dlsym(RTLD_DEFAULT, name);
    if (!address)
        throw Error(std::string("Native API unavailable: ") + name);
    return reinterpret_cast<T>(address);
}
uint32_t connection() {
    static auto function = symbol<uint32_t (*)()>("SLSMainConnectionID");
    return function();
}
// An AppKit panel that joins all Spaces still slides with the source desktop.
// Keep only our own panel in a temporary, unmanaged Space. Resolve the entire
// API, including cleanup, before creating anything.
struct BackdropAPI {
    uint64_t (*create)(uint32_t, int, CFDictionaryRef) = symbol<decltype(create)>("SLSSpaceCreate");
    void (*destroy)(uint32_t, uint64_t) = symbol<decltype(destroy)>("SLSSpaceDestroy");
    void (*level)(uint32_t, uint64_t, int) = symbol<decltype(level)>("SLSSpaceSetAbsoluteLevel");
    void (*show)(uint32_t, CFArrayRef) = symbol<decltype(show)>("SLSShowSpaces");
    void (*attach)(uint32_t, uint64_t, CFArrayRef,
                   uint32_t) = symbol<decltype(attach)>("SLSSpaceAddWindowsAndRemoveFromSpaces");
};
const BackdropAPI &backdropAPI() {
    static const BackdropAPI api;
    return api;
}
template <typename T> T cast(CFTypeRef value, CFTypeID type) {
    return value && CFGetTypeID(value) == type ? static_cast<T>(value) : nullptr;
}
CFTypeRef get(CFDictionaryRef dictionary, CFStringRef key) {
    return dictionary ? CFDictionaryGetValue(dictionary, key) : nullptr;
}
uint64_t number(CFTypeRef value) {
    auto n = cast<CFNumberRef>(value, CFNumberGetTypeID());
    int64_t result = 0;
    if (!n || !CFNumberGetValue(n, kCFNumberSInt64Type, &result))
        throw Error("Malformed native Space/window ID");
    return static_cast<uint64_t>(result);
}
std::string string(CFTypeRef value) {
    auto s = cast<CFStringRef>(value, CFStringGetTypeID());
    if (!s)
        throw Error("Malformed native display identifier");
    std::string result(
        CFStringGetMaximumSizeForEncoding(CFStringGetLength(s), kCFStringEncodingUTF8) + 1, '\0');
    if (!CFStringGetCString(s, result.data(), result.size(), kCFStringEncodingUTF8))
        throw Error("Cannot decode display identifier");
    result.resize(strlen(result.c_str()));
    return result;
}
std::string displayUUID(CGDirectDisplayID id) {
    CFRef<CFUUIDRef> uuid(CGDisplayCreateUUIDFromDisplayID(id));
    if (!uuid)
        throw Error("Cannot identify display");
    CFRef<CFStringRef> text(CFUUIDCreateString(nullptr, uuid.get()));
    return string(text.get());
}
CFRef<CFArrayRef> memberships(CFArrayRef windows) {
    static auto function =
        symbol<CFArrayRef (*)(uint32_t, int32_t, CFArrayRef)>("SLSCopySpacesForWindows");
    CFRef<CFArrayRef> result(function(connection(), 7, windows));
    if (!result || CFGetTypeID(result.get()) != CFArrayGetTypeID())
        throw Error("Cannot read native window membership");
    return result;
}
using AssignToSpace = void (*)(uint32_t, pid_t, uint64_t);
AssignToSpace assignToSpace() {
    static const auto assign = []() -> AssignToSpace {
        try {
            return symbol<AssignToSpace>("SLSProcessAssignToSpace");
        } catch (const Error &) {
            return nullptr;
        }
    }();
    return assign;
}
bool hasDesktopBinding(pid_t pid) {
    CFRef<CFPropertyListRef> bindings(
        CFPreferencesCopyAppValue(CFSTR("app-bindings"), CFSTR("com.apple.spaces")));
    if (!bindings)
        return false;
    auto dictionary = cast<CFDictionaryRef>(bindings.get(), CFDictionaryGetTypeID());
    @autoreleasepool {
        NSString *bundle =
            [NSRunningApplication runningApplicationWithProcessIdentifier:pid].bundleIdentifier;
        return !dictionary || !bundle ||
               CFDictionaryContainsKey(dictionary, (__bridge CFStringRef)bundle);
    }
}
bool onlyWindowOnAnySpace(const Window &window) {
    // AX can omit windows on other desktops. Check WindowServer too, including
    // offscreen and minimized windows, without reading titles or window pixels.
    CFRef<CFArrayRef> list(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID));
    if (!list)
        return false;
    CFRef<CFMutableArrayRef> others(CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks));
    bool found = false;
    for (CFIndex i = 0; i < CFArrayGetCount(list.get()); ++i) {
        auto info =
            cast<CFDictionaryRef>(CFArrayGetValueAtIndex(list.get(), i), CFDictionaryGetTypeID());
        if (number(get(info, kCGWindowOwnerPID)) != static_cast<uint64_t>(window.pid))
            continue;
        auto id = get(info, kCGWindowNumber);
        if (number(id) == window.id) {
            found = get(info, kCGWindowIsOnscreen) == kCFBooleanTrue &&
                    number(get(info, kCGWindowLayer)) == 0;
        } else {
            CFArrayAppendValue(others.get(), id);
        }
    }
    // AppKit creates auxiliary windows with no Space at all. An additional
    // window on *any* Space rules out a process-wide assignment.
    return found &&
           (!CFArrayGetCount(others.get()) || !CFArrayGetCount(memberships(others.get()).get()));
}
uint32_t windowID(AXUIElementRef element) {
    static auto function = symbol<AXError (*)(AXUIElementRef, uint32_t *)>("_AXUIElementGetWindow");
    uint32_t id = 0;
    const auto status = function(element, &id);
    if (status == kAXErrorAPIDisabled)
        throw Error("Accessibility access is disabled; enable Spacewing in System Settings", 77);
    if (status != kAXErrorSuccess || !id)
        throw FocusUnavailable("Cannot identify focused window for carrying; ordinary workspace "
                               "switching is still available");
    return id;
}
CFRef<AXUIElementRef> focusElement(int pid) {
    CFRef<AXUIElementRef> app(AXUIElementCreateApplication(pid));
    AXUIElementSetMessagingTimeout(app.get(), 0.25);
    CFTypeRef value = nullptr;
    const auto status = AXUIElementCopyAttributeValue(app.get(), kAXFocusedWindowAttribute, &value);
    CFRef<CFTypeRef> owner(value);
    if (status == kAXErrorNoValue || status == kAXErrorAttributeUnsupported)
        return {};
    if (status == kAXErrorAPIDisabled)
        throw Error("Accessibility access is disabled; enable Spacewing in System Settings", 77);
    if (status != kAXErrorSuccess)
        throw FocusUnavailable("Cannot query focused window (AX " + std::to_string(status) + ")",
                               75);
    auto window = cast<AXUIElementRef>(value, AXUIElementGetTypeID());
    if (!window)
        return {};
    CFRetain(window);
    AXUIElementSetMessagingTimeout(window, 0.25);
    return CFRef<AXUIElementRef>(window);
}
} // namespace

std::optional<uint64_t> Snapshot::neighbor(int offset) const {
    auto next = static_cast<int64_t>(current) + offset;
    return next >= 0 && next < static_cast<int64_t>(spaces.size()) ? std::optional(spaces[next])
                                                                   : std::nullopt;
}
std::string Snapshot::summary() const {
    return "Space " + std::to_string(current + 1) + " of " + std::to_string(spaces.size()) +
           " (id " + std::to_string(id()) + ", display " + display + ")";
}
Snapshot selectSnapshot(const std::vector<Snapshot> &displays, const std::string &requested) {
    if (displays.size() == 1 && (displays.front().display == "Main" || requested.empty()))
        return displays.front(); // Shared Spaces use the synthetic "Main" identifier.
    for (const auto &display : displays)
        if (display.display == requested)
            return display;
    throw Error("Cannot read native Spaces for the target display; it may have disconnected", 75);
}
Snapshot snapshot(const std::string &display) {
    static auto copy = symbol<CFArrayRef (*)(uint32_t)>("SLSCopyManagedDisplaySpaces");
    static auto active = symbol<uint64_t (*)(uint32_t)>("SLSGetActiveSpace");
    CFRef<CFArrayRef> raw(copy(connection()));
    if (!raw || CFGetTypeID(raw.get()) != CFArrayGetTypeID())
        throw Error("WindowServer did not return a native Space list");
    std::vector<Snapshot> displays;
    for (CFIndex i = 0; i < CFArrayGetCount(raw.get()); ++i) {
        auto item =
            cast<CFDictionaryRef>(CFArrayGetValueAtIndex(raw.get(), i), CFDictionaryGetTypeID());
        if (!item)
            throw Error("Malformed native display topology");
        Snapshot result;
        result.display = string(get(item, CFSTR("Display Identifier")));
        auto spaces = cast<CFArrayRef>(get(item, CFSTR("Spaces")), CFArrayGetTypeID());
        if (!spaces || !CFArrayGetCount(spaces))
            throw Error("Native display has no Spaces");
        for (CFIndex j = 0; j < CFArrayGetCount(spaces); ++j) {
            auto space =
                cast<CFDictionaryRef>(CFArrayGetValueAtIndex(spaces, j), CFDictionaryGetTypeID());
            result.spaces.push_back(number(get(space, CFSTR("id64"))));
        }
        if (std::set<uint64_t>(result.spaces.begin(), result.spaces.end()).size() !=
            result.spaces.size())
            throw Error("Duplicate native Space IDs");
        auto current =
            cast<CFDictionaryRef>(get(item, CFSTR("Current Space")), CFDictionaryGetTypeID());
        uint64_t currentID = current ? number(get(current, CFSTR("id64"))) : active(connection());
        auto found = std::find(result.spaces.begin(), result.spaces.end(), currentID);
        if (found == result.spaces.end())
            throw Error("Current native Space is absent from topology");
        result.current = found - result.spaces.begin();
        displays.push_back(std::move(result));
    }
    if (display.empty()) {
        const auto activeID = active(connection());
        for (const auto &candidate : displays)
            if (candidate.id() == activeID)
                return candidate;
        throw Error("Active native Space is absent from topology", 75);
    }
    return selectSnapshot(displays, display);
}
std::optional<std::string> soleDisplay() {
    CGDirectDisplayID displays[2];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(2, displays, &count) != kCGErrorSuccess || count != 1 || !trusted())
        return {};
    return displayUUID(displays[0]);
}
std::string cursorDisplay() {
    CFRef<CGEventRef> event(CGEventCreate(nullptr));
    if (!event)
        throw Error("Cannot read pointer position");
    CGDirectDisplayID id = 0;
    uint32_t count = 0;
    if (CGGetDisplaysWithPoint(CGEventGetLocation(event.get()), 1, &id, &count) !=
            kCGErrorSuccess ||
        !count)
        throw Error("Pointer is not on a connected display");
    return displayUUID(id);
}
CGPoint displayCenter(const std::string &display) {
    uint32_t count = 0;
    if (CGGetActiveDisplayList(0, nullptr, &count) != kCGErrorSuccess)
        throw Error("Cannot enumerate displays");
    std::vector<CGDirectDisplayID> ids(count);
    if (CGGetActiveDisplayList(count, ids.data(), &count) != kCGErrorSuccess)
        throw Error("Cannot enumerate displays");
    for (auto id : ids)
        if (displayUUID(id) == display) {
            auto bounds = CGDisplayBounds(id);
            return {CGRectGetMidX(bounds), CGRectGetMidY(bounds)};
        }
    throw Error("The focused display is no longer connected", 75);
}
std::vector<uint64_t> windowSpaces(uint32_t window) {
    int64_t id = window;
    CFRef<CFNumberRef> number(CFNumberCreate(nullptr, kCFNumberSInt64Type, &id));
    const void *value = number.get();
    CFRef<CFArrayRef> windows(CFArrayCreate(nullptr, &value, 1, &kCFTypeArrayCallBacks));
    auto spaces = memberships(windows.get());
    std::vector<uint64_t> result;
    for (CFIndex i = 0; i < CFArrayGetCount(spaces.get()); ++i)
        result.push_back(spacewing::workspace::number(CFArrayGetValueAtIndex(spaces.get(), i)));
    return result;
}
bool isDesktop(uint64_t space) {
    static auto function = symbol<int32_t (*)(uint32_t, uint64_t)>("SLSSpaceGetType");
    return function(connection(), space) == 0;
}
uint64_t activeSpaceID() {
    static auto function = symbol<uint64_t (*)(uint32_t)>("SLSGetActiveSpace");
    return function(connection());
}
std::optional<bool> spaceHasWindows(uint64_t space) {
    try {
        CFRef<CFArrayRef> list(
            CGWindowListCopyWindowInfo(kCGWindowListExcludeDesktopElements, kCGNullWindowID));
        if (!list)
            return {};
        CFRef<CFMutableArrayRef> ids(CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks));
        for (CFIndex i = 0; i < CFArrayGetCount(list.get()); ++i) {
            auto info = cast<CFDictionaryRef>(CFArrayGetValueAtIndex(list.get(), i),
                                              CFDictionaryGetTypeID());
            if (info && number(get(info, kCGWindowLayer)) == 0) {
                auto id = get(info, kCGWindowNumber);
                if (id)
                    CFArrayAppendValue(ids.get(), id);
            }
        }
        if (!CFArrayGetCount(ids.get()))
            return false;
        auto spaces = memberships(ids.get());
        for (CFIndex i = 0; i < CFArrayGetCount(spaces.get()); ++i)
            if (number(CFArrayGetValueAtIndex(spaces.get(), i)) == space)
                return true;
        return false;
    } catch (...) {
        return {};
    } // Unknown is not proof of an empty desktop.
}
std::string osVersion() {
    size_t size = 0;
    if (sysctlbyname("kern.osproductversion", nullptr, &size, nullptr, 0) || !size)
        throw Error("Cannot read OS version");
    std::string text(size, '\0');
    if (sysctlbyname("kern.osproductversion", text.data(), &size, nullptr, 0))
        throw Error("Cannot read OS version");
    text.resize(strlen(text.c_str()));
    return text;
}
static std::pair<int, int> systemVersion(const std::string &version) {
    const auto end = version.data() + version.size();
    auto cursor = version.data();
    auto component = [&] {
        int value = 0;
        auto result = std::from_chars(cursor, end, value);
        if (result.ec != std::errc{} || value < 0 || (result.ptr != end && *result.ptr != '.'))
            throw Error("Invalid OS version");
        cursor = result.ptr;
        return value;
    };
    int major = component();
    if (!major)
        throw Error("Invalid OS version");
    if (cursor == end)
        return {major, 0};
    ++cursor;
    return {major, component()};
}
bool needsAugmentation(const std::string &version) {
    return systemVersion(version) >= std::pair{27, 0};
}
bool needsMoveWorkaround(const std::string &version) {
    // The old per-window operations still resolve on 27.3 but do not move windows.
    return systemVersion(version) >= std::pair{27, 3};
}
std::optional<Window> focusedWindow() {
    if (!trusted())
        throw Error("Accessibility is required. Grant Spacewing.app access in System Settings > "
                    "Privacy & Security > Accessibility, then restart the app.",
                    77);
    int pid = frontmostPID();
    if (!pid)
        return {};
    auto element = focusElement(pid);
    if (!element)
        return {};
    Window result;
    result.id = windowID(element.get());
    result.pid = pid;
    result.element = std::move(element);
    CFTypeRef fullscreen = nullptr;
    AXUIElementCopyAttributeValue(result.element.get(), CFSTR("AXFullScreen"), &fullscreen);
    CFRef<CFTypeRef> owner(fullscreen);
    result.fullscreen = fullscreen && CFEqual(fullscreen, kCFBooleanTrue);
    static auto display =
        symbol<CFStringRef (*)(uint32_t, uint32_t)>("SLSCopyManagedDisplayForWindow");
    CFRef<CFStringRef> name(display(connection(), result.id));
    if (!name)
        throw FocusUnavailable("Cannot locate focused window's display");
    result.display = string(name.get());
    return result;
}
void restoreFocus(const Window &window, bool forceRaise) {
    if (!forceRaise && activePID(window.pid)) {
        auto focused = focusElement(window.pid);
        if (focused && windowID(focused.get()) == window.id)
            return;
    }
    const auto status =
        AXUIElementSetAttributeValue(window.element.get(), kAXMainAttribute, kCFBooleanTrue);
    if (status != kAXErrorSuccess && status != kAXErrorAttributeUnsupported)
        throw Error("Window moved, but setting its main state failed");
    if (AXUIElementPerformAction(window.element.get(), kAXRaiseAction) != kAXErrorSuccess ||
        (!activePID(window.pid) && !activatePID(window.pid)))
        throw Error("Window moved, but restoring focus failed");
}
PointerRoute::PointerRoute(const std::string &display) {
    if (display == "Main" || cursorDisplay() == display)
        return;
    CFRef<CGEventRef> event(CGEventCreate(nullptr));
    if (!event)
        throw Error("Cannot read pointer position");
    original_ = CGEventGetLocation(event.get());
    routed_ = displayCenter(display);
    if (CGWarpMouseCursorPosition(routed_) != kCGErrorSuccess)
        throw Error("Cannot route gesture to focused display");
    moved_ = true;
}
PointerRoute::~PointerRoute() {
    if (!moved_)
        return;
    CFRef<CGEventRef> event(CGEventCreate(nullptr));
    if (!event)
        return;
    const auto position = CGEventGetLocation(event.get());
    if (std::abs(position.x - routed_.x) < 1 && std::abs(position.y - routed_.y) < 1)
        CGWarpMouseCursorPosition(original_);
}
std::string diagnostics(CarryOptions options) {
    std::string result = "macOS: " + osVersion() +
                         "\nAccessibility: " + (trusted() ? "granted" : "not granted") + "\n" +
                         moveDiagnostics(options) + "\n";
    try {
        result += snapshot(cursorDisplay()).summary() + "\n";
    } catch (const std::exception &e) {
        result += "Native Spaces: " + std::string(e.what()) + "\n";
    }
    return result;
}
bool canMoveWindows(bool fullscreenTarget) {
    static void *library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
                                  RTLD_LAZY | RTLD_GLOBAL);
    return library && BFCanMoveWindows(fullscreenTarget);
}
bool canAssignToSpace() { return assignToSpace() != nullptr; }
void requireMouseReleased() {
    for (auto button : {kCGMouseButtonLeft, kCGMouseButtonRight, kCGMouseButtonCenter})
        if (CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, button))
            throw Error("Release the mouse before carrying a window", 75);
}
void requireBackdropSupport() { backdropAPI(); }
CGDirectDisplayID backdropDisplayFor(const std::string &display, CGPoint titleBar) {
    requireBackdropSupport();
    CGDirectDisplayID id = 0;
    uint32_t count = 0;
    if (CGGetDisplaysWithPoint(titleBar, 1, &id, &count) != kCGErrorSuccess || count != 1 ||
        (display != "Main" && displayUUID(id) != display))
        throw Error("Cannot locate the title bar on the focused display", 75);
    return id;
}

struct CarryBackdrop::Impl {
    const uint32_t cid = connection();
    uint64_t space = 0;
    NSPanel *panel = nil;
    CGDirectDisplayID display = 0;

    ~Impl() {
        [panel orderOut:nil];
        [panel close];
        if (space)
            backdropAPI().destroy(cid, space);
    }
};

CarryBackdrop::CarryBackdrop(CGDirectDisplayID display, uint32_t window, CGRect bounds) {
    mainSync([&] {
        NSScreen *target = nil;
        for (NSScreen *screen in NSScreen.screens)
            if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == display)
                target = screen;
        if (!target)
            throw Error("Display disconnected before carrying", 75);

        const auto &api = backdropAPI();
        // Keep the partial construction on the main thread for error cleanup.
        auto state = std::make_unique<Impl>();
        state->display = display;
        const auto cid = state->cid;
        constexpr int unmanaged = 1;
        state->space = api.create(cid, unmanaged, nullptr);
        if (!state->space)
            throw Error("Cannot create the stationary background", 75);
        api.level(cid, state->space, NSNormalWindowLevel);
        api.show(cid, (__bridge CFArrayRef) @[ @(state->space) ]);

        auto frame = target.frame;
        NSPanel *panel = [[NSPanel alloc]
            initWithContentRect:frame
                      styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                        backing:NSBackingStoreBuffered
                          defer:NO];
        state->panel = panel;
        panel.identifier = @"spacewing.carry.backdrop";
        panel.releasedWhenClosed = NO;
        panel.animationBehavior = NSWindowAnimationBehaviorNone;
        panel.collectionBehavior =
            NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
        panel.level = NSNormalWindowLevel;
        panel.opaque = NO;
        panel.backgroundColor = NSColor.clearColor;
        panel.ignoresMouseEvents = YES;
        panel.hidesOnDeactivate = NO;
        panel.hasShadow = NO;
        auto view = [[SpacewingCarryBackground alloc]
            initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
        const auto origin = CGDisplayBounds(display).origin;
        view.opening = CGRectOffset(bounds, -origin.x, -origin.y);
        panel.contentView = view;
        [panel setFrame:frame display:YES];
        [panel orderWindow:NSWindowBelow relativeTo:window];
        [panel display];
        if (!panel.visible || panel.windowNumber <= 0 || !NSEqualRects(panel.frame, frame))
            throw Error("Cannot show the stationary background", 75);
        api.attach(cid, state->space, (__bridge CFArrayRef) @[ @(panel.windowNumber) ], 0x7);
        if (!windowSpaces(panel.windowNumber).empty())
            throw Error("The background is still attached to a desktop", 75);

        // A slow AX or WindowServer query must not leave the desktop covered.
        __weak NSPanel *weakPanel = panel;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
          [weakPanel orderOut:nil];
        });
        impl_ = std::move(state);
    });
}
CarryBackdrop::~CarryBackdrop() {
    mainSync([&] { impl_.reset(); });
}
void CarryBackdrop::requireVisible() const {
    mainSync([&] {
        auto panel = impl_->panel;
        auto screen = panel.screen;
        if (!panel.visible || !NSEqualRects(panel.frame, screen.frame) ||
            [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] != impl_->display)
            throw Error("The stationary background disappeared before switching", 75);
    });
}

bool canMoveSingleWindow(const Window &window) {
    if (!canAssignToSpace() || window.pid <= 0 || !window.id || !window.element ||
        window.fullscreen || hasDesktopBinding(window.pid))
        return false;
    try {
        CFRef<AXUIElementRef> app(AXUIElementCreateApplication(window.pid));
        AXUIElementSetMessagingTimeout(app.get(), 0.1);
        CFTypeRef value = nullptr;
        if (AXUIElementCopyAttributeValue(app.get(), kAXWindowsAttribute, &value) !=
            kAXErrorSuccess)
            return false;
        CFRef<CFTypeRef> owner(value);
        auto windows = cast<CFArrayRef>(value, CFArrayGetTypeID());
        if (!windows || CFArrayGetCount(windows) != 1)
            return false;
        auto only =
            cast<AXUIElementRef>(CFArrayGetValueAtIndex(windows, 0), AXUIElementGetTypeID());
        return only && CFEqual(only, window.element.get()) && onlyWindowOnAnySpace(window);
    } catch (const Error &) {
        return false; // An incomplete inventory must never authorize an app-wide move.
    }
}
void moveSingleWindow(const Window &window, uint64_t space,
                      const std::function<void()> &checkDestination) {
    auto focused = focusedWindow();
    if (!focused || focused->id != window.id || focused->pid != window.pid ||
        focused->display != window.display || !canMoveSingleWindow(*focused))
        throw Error("Focused window or app window list changed before carrying", 75);
    checkDestination();
    requireMouseReleased();
    const auto assign = assignToSpace();
    const auto cid = connection();
    // Issue both requests together. Clear the temporary assignment before
    // observing membership or switching so future windows remain unpinned.
    assign(cid, window.pid, space);
    assign(cid, window.pid, 0);
}
void submitWindowMove(uint32_t window, uint64_t space, bool fullscreenTarget) {
    bool submitted = false;
    mainSync([&] { submitted = BFSubmitWindowMove(window, space, fullscreenTarget); });
    if (!submitted)
        throw Error("Could not submit native window move; no switch gesture posted");
}
void activateEmptyDesktop(const std::string &display, uint64_t space) {
    try {
        if (snapshot(display).id() == space && activeSpaceID() == space)
            [NSApp activateIgnoringOtherApps:YES];
    } catch (...) {
    }
}
void observeWorkspace(const std::function<void()> &changed, const std::function<void()> &woke,
                      const std::function<void()> &displayChanged) {
    auto changedAction = changed;
    auto wokeAction = woke;
    auto displayAction = displayChanged;
    auto center = NSWorkspace.sharedWorkspace.notificationCenter;
    [center addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *) {
                      changedAction();
                    }];
    [center addObserverForName:NSWorkspaceDidActivateApplicationNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *) {
                      displayAction();
                    }];
    [NSNotificationCenter.defaultCenter
        addObserverForName:NSApplicationDidChangeScreenParametersNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *) {
                  displayAction();
                }];
    [center addObserverForName:NSWorkspaceDidWakeNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *) {
                      wokeAction();
                    }];
    [center addObserverForName:NSWorkspaceSessionDidBecomeActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *) {
                      wokeAction();
                    }];
}
} // namespace spacewing::workspace
