#pragma once
#include "native.h"

namespace spacewing::workspace {
struct DesktopKey {
    CGKeyCode code;
    CGEventFlags flags;
    auto operator<=>(const DesktopKey &) const = default;
};
DesktopKey missionControlKey(int direction);
std::string moveDiagnostics(CarryOptions options = {});
CGPoint titleBarPoint(const Window &window, std::optional<CGPoint> previous = {});
void dragToDesktop(const Window &window, CGPoint point, int direction, DesktopKey key,
                   const std::function<void()> &checkDestination);
} // namespace spacewing::workspace
