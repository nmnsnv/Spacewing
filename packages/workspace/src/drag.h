#pragma once
#include "native.h"
#include <memory>

namespace spacewing::workspace {
struct DragTarget {
    CGPoint point;
    CGRect bounds;
};
// The backdrop stays behind the held window until the desktop lands.
void requireBackdropSupport();
CGDirectDisplayID backdropDisplayFor(const std::string &display, CGPoint titleBar);
class CarryBackdrop {
public:
    CarryBackdrop(CGDirectDisplayID display, uint32_t window, CGRect bounds);
    ~CarryBackdrop();
    void requireVisible() const;

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

struct DesktopKey {
    CGKeyCode code;
    CGEventFlags flags;
    auto operator<=>(const DesktopKey &) const = default;
};
DesktopKey missionControlKey(int direction);
std::string moveDiagnostics(CarryOptions options = {});
DragTarget dragTarget(const Window &window, std::optional<CGPoint> previous = {});
void dragToDesktop(const Window &window, DragTarget target, int direction, DesktopKey key,
                   const std::function<void()> &checkDestination);
} // namespace spacewing::workspace
