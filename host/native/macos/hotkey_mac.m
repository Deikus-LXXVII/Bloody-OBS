#import <Carbon/Carbon.h>
#include <stdatomic.h>
#import "mac_internal.h"

#define BH_MAC_HOTKEY_SIGNATURE 'BOBS'
#define BH_MAC_HOTKEY_PUMP_LIMIT 64

@interface BhMacHotkey : NSObject {
@public
    uint64_t handle;
    uint32_t keycode;
    uint32_t modifiers;
    EventHotKeyRef reference;
}
@end

@implementation BhMacHotkey
@end

static _Atomic uint32_t g_hotkey_count;

static const EventTypeSpec g_hotkey_events[] = {
    {kEventClassKeyboard, kEventHotKeyPressed},
    {kEventClassKeyboard, kEventHotKeyReleased}
};

static OSStatus bh_mac_hotkey_handle(EventHandlerCallRef next, EventRef event, void *context) {
    (void)context;
    EventHotKeyID identifier = {0};
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(identifier), NULL, &identifier)
            != noErr
        || identifier.signature != BH_MAC_HOTKEY_SIGNATURE) {
        return CallNextEventHandler(next, event);
    }
    BhMacHotkey *hotkey = bh_mac_lookup(identifier.id, BhMacHotkey.class);
    if (hotkey != nil) {
        uint32_t pressed = GetEventKind(event) == kEventHotKeyPressed ? 1u : 0u;
        bh_mac_push_event(BH_MAC_EV_HOTKEY, pressed, hotkey->handle, hotkey->keycode, hotkey->modifiers);
    }
    return noErr;
}

static bool bh_mac_hotkey_install_handler(void) {
    static EventHandlerRef installed;
    if (installed != NULL) {
        return true;
    }
    return InstallEventHandler(GetApplicationEventTarget(), bh_mac_hotkey_handle, GetEventTypeCount(g_hotkey_events),
                               g_hotkey_events, NULL, &installed) == noErr;
}

uint64_t bh_mac_hotkey_register(uint32_t keycode, uint32_t modifiers) {
    @autoreleasepool {
        BhMacHotkey *hotkey = [[BhMacHotkey alloc] init];
        hotkey->keycode = keycode;
        hotkey->modifiers = modifiers;
        hotkey->handle = bh_mac_register(hotkey);
        __block OSStatus status = paramErr;
        bh_mac_on_main(^{
            EventHotKeyID identifier = {.signature = BH_MAC_HOTKEY_SIGNATURE, .id = (UInt32)hotkey->handle};
            if (bh_mac_hotkey_install_handler()) {
                status = RegisterEventHotKey(keycode, modifiers, identifier, GetApplicationEventTarget(), 0,
                                             &hotkey->reference);
            }
        });
        if (status != noErr) {
            bh_mac_unregister(hotkey->handle);
            bh_common_set_error("the system refused the hotkey, another registration may own it");
            return 0u;
        }
        atomic_fetch_add(&g_hotkey_count, 1u);
        return hotkey->handle;
    }
}

uint32_t bh_mac_hotkey_unregister(uint64_t handle) {
    @autoreleasepool {
        BhMacHotkey *hotkey = bh_mac_claim(handle, BhMacHotkey.class);
        if (hotkey == nil) {
            return 0u;
        }
        bh_mac_on_main(^{
            UnregisterEventHotKey(hotkey->reference);
            hotkey->reference = NULL;
        });
        atomic_fetch_sub(&g_hotkey_count, 1u);
        return 1u;
    }
}

void bh_mac_hotkey_close_all(void) {
    for (BhMacHotkey *hotkey in bh_mac_objects(BhMacHotkey.class)) {
        bh_mac_hotkey_unregister(hotkey->handle);
    }
}

void bh_mac_hotkey_pump(void) {
    if (atomic_load(&g_hotkey_count) == 0u || pthread_main_np() == 0 || (NSApp != nil && NSApp.isRunning)) {
        return;
    }
    @autoreleasepool {
        for (int drained = 0; drained < BH_MAC_HOTKEY_PUMP_LIMIT; ++drained) {
            EventRef event = NULL;
            if (ReceiveNextEvent(GetEventTypeCount(g_hotkey_events), g_hotkey_events, kEventDurationNoWait, true, &event)
                != noErr) {
                return;
            }
            SendEventToEventTarget(event, GetEventDispatcherTarget());
            ReleaseEvent(event);
        }
    }
}
