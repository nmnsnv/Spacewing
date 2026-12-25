#pragma once
#include "native.h"

namespace spacewing::workspace {
// macOS 27.3 still exports the old move operations but ignores submissions.
bool needsTitleBarDrag(const std::string &version);
struct DesktopKey {
    CGKeyCode code;
    CGEventFlags flags;
    auto operator<=>(const DesktopKey &) const = default;
};
DesktopKey missionControlKey(int direction);
std::string moveDiagnostics();
CGPoint titleBarPoint(const Window &window, std::optional<CGPoint> previous = {});
void dragToDesktop(const Window &window, CGPoint point, int direction, DesktopKey key,
                   const std::function<void()> &checkDestination);
} // namespace spacewing::workspace
