#import <Carbon/Carbon.h>
#include <stdatomic.h>
#import "mac_internal.h"

#define BH_MAC_HOTKEY_SIGNATURE 'BOBS'
#define BH_MAC_HOTKEY_PUMP_LIMIT 64

@interface BhMacHotkey : NSObject {
@public
    uint64_t handle;
    uint32_t identifier;
    uint32_t keycode;
    uint32_t modifiers;
    EventHotKeyRef reference;
}
@end

@implementation BhMacHotkey
@end

static _Atomic uint32_t g_hotkey_count;
static _Atomic uint32_t g_handler_installed;
static EventHandlerRef g_handler;
static uint32_t g_last_identifier;

static NSMutableDictionary<NSNumber *, BhMacHotkey *> *bh_mac_hotkeys_by_identifier(void) {
    static NSMutableDictionary<NSNumber *, BhMacHotkey *> *hotkeys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        hotkeys = [NSMutableDictionary dictionary];
    });
    return hotkeys;
}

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
    BhMacHotkey *hotkey = bh_mac_hotkeys_by_identifier()[@(identifier.id)];
    if (hotkey == nil) {
        return eventNotHandledErr;
    }
    uint32_t pressed = GetEventKind(event) == kEventHotKeyPressed ? 1u : 0u;
    bh_mac_push_event(BH_MAC_EV_HOTKEY, pressed, hotkey->handle, hotkey->keycode, hotkey->modifiers);
    return noErr;
}

static bool bh_mac_hotkey_install_handler_on_main(void) {
    if (g_handler != NULL) {
        return true;
    }
    if (InstallEventHandler(GetApplicationEventTarget(), bh_mac_hotkey_handle, GetEventTypeCount(g_hotkey_events),
                            g_hotkey_events, NULL, &g_handler) != noErr) {
        return false;
    }
    atomic_store(&g_handler_installed, 1u);
    return true;
}

static bool bh_mac_hotkey_register_on_main(BhMacHotkey *hotkey) {
    if (!bh_mac_hotkey_install_handler_on_main()) {
        return false;
    }
    hotkey->identifier = ++g_last_identifier;
    EventHotKeyID identifier = {.signature = BH_MAC_HOTKEY_SIGNATURE, .id = hotkey->identifier};
    if (RegisterEventHotKey(hotkey->keycode, hotkey->modifiers, identifier, GetApplicationEventTarget(), 0,
                            &hotkey->reference) != noErr) {
        return false;
    }
    bh_mac_hotkeys_by_identifier()[@(hotkey->identifier)] = hotkey;
    hotkey->handle = bh_mac_register(hotkey);
    atomic_fetch_add(&g_hotkey_count, 1u);
    return true;
}

uint64_t bh_mac_hotkey_register(uint32_t keycode, uint32_t modifiers) {
    @autoreleasepool {
        BhMacHotkey *hotkey = [[BhMacHotkey alloc] init];
        hotkey->keycode = keycode;
        hotkey->modifiers = modifiers;
        __block bool registered = false;
        bh_mac_on_main(^{
            registered = bh_mac_hotkey_register_on_main(hotkey);
        });
        if (!registered) {
            bh_common_set_error("the system refused the hotkey, another registration may own it");
            return 0u;
        }
        return hotkey->handle;
    }
}

uint32_t bh_mac_hotkey_unregister(uint64_t handle) {
    @autoreleasepool {
        if (bh_mac_lookup(handle, BhMacHotkey.class) == nil) {
            return 0u;
        }
        __block uint32_t removed = 0u;
        bh_mac_on_main(^{
            BhMacHotkey *hotkey = bh_mac_claim(handle, BhMacHotkey.class);
            if (hotkey == nil) {
                return;
            }
            UnregisterEventHotKey(hotkey->reference);
            hotkey->reference = NULL;
            [bh_mac_hotkeys_by_identifier() removeObjectForKey:@(hotkey->identifier)];
            atomic_fetch_sub(&g_hotkey_count, 1u);
            removed = 1u;
        });
        return removed;
    }
}

void bh_mac_hotkey_close_all(void) {
    for (BhMacHotkey *hotkey in bh_mac_objects(BhMacHotkey.class)) {
        bh_mac_hotkey_unregister(hotkey->handle);
    }
    if (atomic_load(&g_handler_installed) == 0u) {
        return;
    }
    bh_mac_on_main(^{
        if (atomic_load(&g_hotkey_count) == 0u && g_handler != NULL) {
            RemoveEventHandler(g_handler);
            g_handler = NULL;
            atomic_store(&g_handler_installed, 0u);
        }
    });
}

uint32_t bh_mac_probe_hotkey_identifier(uint64_t handle) {
    BhMacHotkey *hotkey = bh_mac_lookup(handle, BhMacHotkey.class);
    return hotkey != nil ? hotkey->identifier : 0u;
}

static EventRef bh_mac_probe_hotkey_event(uint32_t identifier, uint32_t pressed) CF_RETURNS_RETAINED {
    EventRef event = NULL;
    EventHotKeyID hotkey = {.signature = BH_MAC_HOTKEY_SIGNATURE, .id = identifier};
    if (CreateEvent(NULL, kEventClassKeyboard, pressed != 0u ? kEventHotKeyPressed : kEventHotKeyReleased,
                    GetCurrentEventTime(), kEventAttributeNone, &event) != noErr) {
        return NULL;
    }
    SetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, sizeof(hotkey), &hotkey);
    return event;
}

uint32_t bh_mac_probe_hotkey_post(uint32_t identifier, uint32_t pressed) {
    EventRef event = bh_mac_probe_hotkey_event(identifier, pressed);
    if (event == NULL) {
        return 0u;
    }
    OSStatus status = PostEventToQueue(GetMainEventQueue(), event, kEventPriorityStandard);
    ReleaseEvent(event);
    return status == noErr ? 1u : 0u;
}

uint32_t bh_mac_probe_hotkey_deliver(uint32_t identifier, uint32_t pressed) {
    __block uint32_t handled = 0u;
    bh_mac_on_main(^{
        EventRef event = bh_mac_probe_hotkey_event(identifier, pressed);
        if (event != NULL) {
            handled = SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr ? 1u : 0u;
            ReleaseEvent(event);
        }
    });
    return handled;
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
