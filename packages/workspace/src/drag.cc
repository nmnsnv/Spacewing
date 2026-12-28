#include "drag.h"
#include "gesture.h"
#include "global_hotkey.h"
#include <chrono>
#include <cmath>
#include <dlfcn.h>
#include <thread>

namespace spacewing::workspace {
namespace {
using namespace std::chrono_literals;

CFRef<CFTypeRef> attribute(AXUIElementRef element, CFStringRef name) {
    CFTypeRef value = nullptr;
    AXUIElementCopyAttributeValue(element, name, &value);
    return CFRef<CFTypeRef>(value);
}
CGRect frame(AXUIElementRef element) {
    auto position = attribute(element, kAXPositionAttribute);
    auto size = attribute(element, kAXSizeAttribute);
    CGRect rect{};
    if (!position || !size || CFGetTypeID(position.get()) != AXValueGetTypeID() ||
        CFGetTypeID(size.get()) != AXValueGetTypeID() ||
        !AXValueGetValue(static_cast<AXValueRef>(position.get()), kAXValueTypeCGPoint,
                         &rect.origin) ||
        !AXValueGetValue(static_cast<AXValueRef>(size.get()), kAXValueTypeCGSize, &rect.size))
        throw Error("Cannot read window geometry for a title-bar drag");
    return rect;
}
bool clearTitleBar(const Window &window, CGPoint point, CGRect bounds) {
    if (!CGRectContainsPoint(bounds, point) || point.y < bounds.origin.y + 8 ||
        point.y > bounds.origin.y + 20)
        return false;
    CFRef<AXUIElementRef> system(AXUIElementCreateSystemWide());
    AXUIElementRef element = nullptr;
    if (AXUIElementCopyElementAtPosition(system.get(), point.x, point.y, &element) !=
            kAXErrorSuccess ||
        !element)
        return false;
    CFRef<AXUIElementRef> hit(element);
    if (CFEqual(element, window.element.get()))
        return true;
    // Chromium exposes the empty strip beside the traffic lights as a passive
    // window-sized group. Reject smaller groups (including the tab strip).
    pid_t pid = 0;
    if (AXUIElementGetPid(element, &pid) != kAXErrorSuccess || pid != window.pid)
        return false;
    AXUIElementSetMessagingTimeout(element, 0.1);
    auto owner = attribute(element, kAXWindowAttribute);
    auto role = attribute(element, kAXRoleAttribute);
    if (!owner || !CFEqual(owner.get(), window.element.get()) || !role ||
        !(CFEqual(role.get(), kAXToolbarRole) ||
          (CFEqual(role.get(), kAXGroupRole) && CGRectEqualToRect(frame(element), bounds))))
        return false;
    CFArrayRef actions = nullptr;
    if (AXUIElementCopyActionNames(element, &actions) != kAXErrorSuccess || !actions)
        return false;
    CFRef<CFArrayRef> names(actions);
    return CFArrayGetCount(actions) == 0;
}
CGPoint cursor() {
    CFRef<CGEventRef> event(CGEventCreate(nullptr));
    if (!event)
        throw Error("Cannot read pointer for window carry");
    return CGEventGetLocation(event.get());
}
bool near(CGPoint a, CGPoint b) { return std::abs(a.x - b.x) < 1 && std::abs(a.y - b.y) < 1; }
CFRef<CGEventRef> tagged(CGEventRef event, CGEventFlags flags) {
    if (!event)
        throw Error("Cannot prepare Mission Control window carry");
    CGEventSetFlags(event, flags);
    CGEventSetIntegerValueField(event, kCGEventSourceUserData, eventTag);
    return CFRef<CGEventRef>(event);
}
struct TitleBarHold {
    CGPoint saved, point;
    CGEventRef release;
    ~TitleBarHold() {
        CGEventPost(kCGHIDEventTap, release);
        // Let WindowServer process mouse-up before moving the cursor away.
        std::this_thread::sleep_for(5ms);
        CFRef<CGEventRef> event(CGEventCreate(nullptr));
        if (event && near(CGEventGetLocation(event.get()), point))
            CGWarpMouseCursorPosition(saved);
    }
};
} // namespace

DesktopKey missionControlKey(int direction) {
    // Read the user's actual "Move left/right a space" assignment. Never turn
    // on a disabled shortcut or assume Control+Arrow belongs to Mission Control.
    static auto enabled =
        reinterpret_cast<bool (*)(uint32_t)>(dlsym(RTLD_DEFAULT, "SLSIsSymbolicHotKeyEnabled"));
    static auto read = reinterpret_cast<int (*)(uint32_t, UniChar *, CGKeyCode *, CGEventFlags *)>(
        dlsym(RTLD_DEFAULT, "SLSGetSymbolicHotKeyValue"));
    if (!enabled || !read)
        throw Error("Cannot read Mission Control keyboard shortcuts");
    const uint32_t id = direction < 0 ? 79 : 81;
    UniChar character = 0;
    DesktopKey key{};
    if (!enabled(id) || read(id, &character, &key.code, &key.flags) || key.code >= 128 ||
        !(key.flags & (kCGEventFlagMaskControl | kCGEventFlagMaskAlternate |
                       kCGEventFlagMaskCommand | kCGEventFlagMaskShift)))
        throw Error(
            std::string("Enable a modified shortcut for Move ") +
            (direction < 0 ? "left" : "right") +
            " a space in System Settings > Keyboard > Keyboard Shortcuts > Mission Control");
    mainSync([&] {
        if (ownsGlobalHotkey({key.code, bool(key.flags & kCGEventFlagMaskControl),
                              bool(key.flags & kCGEventFlagMaskShift),
                              bool(key.flags & kCGEventFlagMaskAlternate),
                              bool(key.flags & kCGEventFlagMaskCommand)}))
            throw Error("Mission Control and Spacewing must use different desktop shortcuts");
    });
    return key;
}
std::string moveDiagnostics(CarryOptions options) {
    if (!needsMoveWorkaround(osVersion()))
        return std::string("Native window move: ") +
               (canMoveWindows() ? "available" : "unavailable");
    std::string result = "Fast single-window carry: ";
    result += !options.fastSingleWindow ? "disabled"
              : canAssignToSpace()      ? "available"
                                        : "unavailable";
    if (options.fallback == CarryFallback::Skip)
        return result + "\nCarry fallback: skip the move";
    if (options.fallback == CarryFallback::Backdrop) {
        result += "\nCarry fallback: Mission Control with a stationary background";
        try {
            requireBackdropSupport();
        } catch (const Error &error) {
            return result + "\n" + error.what();
        }
    } else {
        result += "\nCarry fallback: animated Mission Control title-bar drag (regular desktops)";
    }
    for (int direction : {-1, 1}) {
        result += direction < 0 ? "\nCarry left: " : "\nCarry right: ";
        try {
            missionControlKey(direction);
            result += "shortcut available";
        } catch (const Error &error) {
            result += error.what();
        }
    }
    return result;
}

DragTarget dragTarget(const Window &window, std::optional<CGPoint> previous) {
    auto bounds = frame(window.element.get());
    auto usable = [&](CGPoint point) {
        // AppKit can zoom on two quick holds at the same location even when
        // both events specify a click count of one.
        if (previous && std::abs(point.x - previous->x) < 8 && std::abs(point.y - previous->y) < 8)
            return false;
        return clearTitleBar(window, point, bounds);
    };
    // Stay in the title bar, clear of the controls, resize border and tabs.
    auto zoom = attribute(window.element.get(), kAXZoomButtonAttribute);
    if (zoom && CFGetTypeID(zoom.get()) == AXUIElementGetTypeID()) {
        auto button = frame(static_cast<AXUIElementRef>(zoom.get()));
        if (CGRectContainsRect(bounds, button)) {
            for (double offset : {8., 20.}) {
                CGPoint point{CGRectGetMaxX(button) + 9, CGRectGetMinY(bounds) + offset};
                if (usable(point))
                    return {point, bounds};
            }
        }
    }
    for (double fraction : {0.75, 0.5, 0.25}) {
        CGPoint point{bounds.origin.x + std::floor(bounds.size.width * fraction),
                      bounds.origin.y + 8};
        if (point.x >= bounds.origin.x + 90 && usable(point))
            return {point, bounds};
    }
    throw Error("No clear title bar on the focused window; no drag started");
}

void dragToDesktop(const Window &window, DragTarget target, int direction, DesktopKey key,
                   const std::function<void()> &checkDestination) {
    const auto point = target.point;
    auto down = tagged(
        CGEventCreateMouseEvent(nullptr, kCGEventLeftMouseDown, point, kCGMouseButtonLeft), 0);
    auto up =
        tagged(CGEventCreateMouseEvent(nullptr, kCGEventLeftMouseUp, point, kCGMouseButtonLeft), 0);
    for (auto event : {down.get(), up.get()})
        CGEventSetIntegerValueField(event, kCGMouseEventClickState, 1);
    auto press = tagged(CGEventCreateKeyboardEvent(nullptr, key.code, true), key.flags);
    auto release = tagged(CGEventCreateKeyboardEvent(nullptr, key.code, false), key.flags);
    auto focused = focusedWindow();
    if (!focused || focused->id != window.id || focused->pid != window.pid || focused->fullscreen ||
        focused->display != window.display ||
        !CGRectEqualToRect(frame(focused->element.get()), target.bounds) ||
        !clearTitleBar(*focused, point, target.bounds) || missionControlKey(direction) != key)
        throw Error("Window or Mission Control shortcut changed before carrying", 75);
    checkDestination();
    const auto saved = cursor();
    requireMouseReleased();
    if (CGWarpMouseCursorPosition(point) != kCGErrorSuccess)
        throw Error("Cannot reach window title bar");
    CGEventPost(kCGHIDEventTap, down.get());
    TitleBarHold hold{saved, point, up.get()};
    std::this_thread::sleep_for(20ms);
    if (!CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft) ||
        !near(cursor(), point) || frontmostPID() != window.pid)
        throw Error("Window carry interrupted before switching", 75);
    checkDestination();
    CGEventPost(kCGHIDEventTap, press.get());
    CGEventPost(kCGHIDEventTap, release.get());
    std::this_thread::sleep_for(35ms);
}
} // namespace spacewing::workspace
