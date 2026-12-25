#include "global_hotkey.h"
#include "result.h"
#import <Carbon/Carbon.h>
#include <map>
#include <memory>

namespace spacewing {
namespace {
constexpr UInt32 signature = 0x4c4f524b;
struct Registration {
    GlobalChord chord;
    EventHotKeyID id;
    EventHotKeyRef handle = nullptr;
    ~Registration() {
        if (handle)
            UnregisterEventHotKey(handle);
    }
};
struct Binding {
    std::shared_ptr<Registration> registration;
    HotkeyCallback callback;
};
std::map<uint64_t, Binding> bindings;
UInt32 nextID = 0;

OSStatus dispatchHotkey(EventHandlerCallRef, EventRef event, void *) {
    EventHotKeyID id{};
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, nullptr, sizeof(id),
                          nullptr, &id) != noErr ||
        id.signature != signature)
        return eventNotHandledErr;
    for (auto &[token, binding] : bindings) {
        if (binding.registration->id.id == id.id) {
            auto callback = binding.callback;
            callback(token, GetEventKind(event) == kEventHotKeyPressed);
            return noErr;
        }
    }
    return eventNotHandledErr;
}
std::shared_ptr<Registration> find(GlobalChord chord) {
    for (const auto &[token, binding] : bindings)
        if (binding.registration->chord == chord)
            return binding.registration;
    return {};
}
} // namespace

uint64_t addGlobalHotkey(GlobalChord chord, const std::string &name, HotkeyCallback callback) {
    static const EventTypeSpec events[] = {{kEventClassKeyboard, kEventHotKeyPressed},
                                           {kEventClassKeyboard, kEventHotKeyReleased}};
    static const auto handler = InstallEventHandler(GetApplicationEventTarget(), dispatchHotkey, 2,
                                                    events, nullptr, nullptr);
    if (handler != noErr)
        throw Error("Cannot install global hotkey handler");
    const auto token = ++nextID;
    // During a config swap the other feature can still own this chord until the
    // new settings commit. Share the native handle until the old owner retires.
    auto registration = find(chord);
    if (!registration) {
        registration = std::make_shared<Registration>();
        registration->chord = chord;
        registration->id = {signature, token};
        const UInt32 flags = (chord.control ? controlKey : 0) | (chord.shift ? shiftKey : 0) |
                             (chord.option ? optionKey : 0) | (chord.command ? cmdKey : 0);
        auto status =
            RegisterEventHotKey(chord.key, flags, registration->id, GetApplicationEventTarget(),
                                kEventHotKeyExclusive, &registration->handle);
        if (status != noErr)
            throw Error("Cannot register " + name + " (status " + std::to_string(status) +
                            "); choose a shortcut not used by another app or macOS.",
                        78);
    }
    bindings.emplace(token, Binding{registration, std::move(callback)});
    return token;
}
void removeGlobalHotkey(uint64_t token) { bindings.erase(token); }
bool ownsGlobalHotkey(GlobalChord chord) { return bool(find(chord)); }
} // namespace spacewing
