#pragma once
#include <cstdint>
#include <functional>
#include <string>

namespace spacewing {
// Main-thread registrations for exact chords. Only matching presses and releases
// are delivered. Keep the platform flags separate from each feature's key model.
struct GlobalChord {
    unsigned key;
    bool control, shift, option, command;
    bool operator==(const GlobalChord &) const = default;
};
using HotkeyCallback = std::function<void(uint64_t, bool)>;
uint64_t addGlobalHotkey(GlobalChord chord, const std::string &name, HotkeyCallback callback);
void removeGlobalHotkey(uint64_t token);
bool ownsGlobalHotkey(GlobalChord chord);
} // namespace spacewing
