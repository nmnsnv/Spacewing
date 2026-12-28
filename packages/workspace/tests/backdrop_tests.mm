#include "drag.h"
#import <AppKit/AppKit.h>
#include <iostream>

using namespace spacewing;
using namespace spacewing::workspace;

namespace {
void check(bool condition, const char *message) {
    if (!condition)
        throw std::runtime_error(message);
}

NSWindow *visibleBackdrop() {
    for (NSWindow *window in NSApp.windows)
        if (window.visible && [window.identifier isEqualToString:@"spacewing.carry.backdrop"])
            return window;
    return nil;
}

void verify() {
    // Use a transparent fixture and a full-display opening. This exercises the
    // actual panel lifecycle without covering apps, posting input or switching.
    const auto display = CGMainDisplayID();
    const auto bounds = CGDisplayBounds(display);
    auto fixture = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, 20, 20)
                  styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                    backing:NSBackingStoreBuffered
                      defer:NO];
    fixture.releasedWhenClosed = NO;
    fixture.opaque = NO;
    fixture.backgroundColor = NSColor.clearColor;
    fixture.hasShadow = NO;
    fixture.hidesOnDeactivate = NO;
    fixture.ignoresMouseEvents = YES;
    [fixture orderFrontRegardless];
    struct Interrupted {};
    try {
        CarryBackdrop backdrop(display, fixture.windowNumber, bounds);
        backdrop.requireVisible();
        auto panel = visibleBackdrop();
        check(panel && panel.ignoresMouseEvents && !panel.keyWindow, "non-interactive panel");
        check(windowSpaces(panel.windowNumber).empty(), "panel must be outside managed desktops");
        throw Interrupted{};
    } catch (const Interrupted &) {
        check(!visibleBackdrop(), "interrupted carry left the panel visible");
    }
    {
        CarryBackdrop backdrop(display, fixture.windowNumber, bounds);
        backdrop.requireVisible();
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.25]];
        check(!visibleBackdrop(), "timeout left the panel visible");
        bool stopped = false;
        try {
            backdrop.requireVisible();
        } catch (const Error &error) {
            stopped = error.code == 75;
        }
        check(stopped, "expired backdrop must stop the switch");
    }
    [fixture close];
}
} // namespace

int main() {
    @autoreleasepool {
        try {
            uint32_t displays = 0;
            if (!needsMoveWorkaround(osVersion()) ||
                CGGetActiveDisplayList(0, nullptr, &displays) != kCGErrorSuccess || !displays)
                return 77;
            initializeApplication();
            if (!NSScreen.screens.count)
                return 77;
            verify();
        } catch (const std::exception &error) {
            std::cerr << "FAIL: " << error.what() << '\n';
            return 1;
        }
    }
}
