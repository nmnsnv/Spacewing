#include "hotkeys.h"
#include "global_hotkey.h"

namespace spacewing::workspace {
namespace {
HotkeyCallback hotkeyCallback;
}
void installHotkeys(const std::function<void(uint64_t, bool)> &callback) {
    hotkeyCallback = callback;
}
uint64_t registerHotkey(Shortcut shortcut) {
    auto modifiers = shortcut.modifiers;
    return addGlobalHotkey({shortcut.key, bool(modifiers & Control), bool(modifiers & Shift),
                            bool(modifiers & Option), bool(modifiers & CommandKey)},
                           shortcut.text(), hotkeyCallback);
}
void unregisterHotkey(uint64_t id) { removeGlobalHotkey(id); }
} // namespace spacewing::workspace
