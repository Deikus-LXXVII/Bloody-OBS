#import "mac_internal.h"
#include <math.h>
#include <os/lock.h>

#define BH_MAC_UI_EVENT_DOWN 4ull
#define BH_MAC_UI_EVENT_UP 5ull
#define BH_MAC_UI_UNITS_PER_POINT 16.0
#define BH_MAC_UI_BUTTON_SHIFT 16u
#define BH_MAC_UI_BUTTON_RIGHT 1u
#define BH_MAC_UI_BUTTON_MIDDLE 2u
#define BH_MAC_NS_BUTTON_MIDDLE 2

typedef struct BhMacUiPost {
    uint64_t count;
    uint64_t host;
    uint64_t kind;
    uint64_t mods;
    int64_t a;
    int64_t b;
} BhMacUiPost;

static BhMacUiPost g_unlinked_post;

__attribute__((weak)) void *blood_mac_nswindow(uint64_t host) {
    (void)host;
    return NULL;
}

__attribute__((weak)) uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b) {
    g_unlinked_post = (BhMacUiPost){g_unlinked_post.count + 1u, host, kind, mods, a, b};
    return 0u;
}

__attribute__((weak)) float blood_ui_ui_scale(uint64_t host) {
    (void)host;
    return 1.0f;
}

@interface BhMacAdoptedWindow : NSObject {
@public
    __weak NSWindow *window;
    uint64_t uiHost;
    uint32_t flags;
    uint32_t pressedButtons;
    id closeObserver;
}
@end

@implementation BhMacAdoptedWindow
@end

@interface BhMacProbeWindow : NSWindow {
@public
    uint64_t receivedClicks;
}
@end

@implementation BhMacProbeWindow
- (void)sendEvent:(NSEvent *)event {
    (void)event;
    receivedClicks += 1u;
}
@end

@interface BhMacProbeContentView : NSView
@end

@implementation BhMacProbeContentView
- (BOOL)isFlipped {
    return YES;
}
@end

static os_unfair_lock g_adopted_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<BhMacAdoptedWindow *> *g_adopted;
static id g_click_monitor;
static NSMutableDictionary<NSNumber *, BhMacProbeWindow *> *g_probe_windows;

static NSArray<BhMacAdoptedWindow *> *bh_mac_adopted_windows(void) {
    os_unfair_lock_lock(&g_adopted_lock);
    NSArray<BhMacAdoptedWindow *> *adopted = [g_adopted copy];
    os_unfair_lock_unlock(&g_adopted_lock);
    return adopted;
}

static BhMacAdoptedWindow *bh_mac_adopted_host(uint64_t ui_host) {
    for (BhMacAdoptedWindow *adopted in bh_mac_adopted_windows()) {
        if (adopted->uiHost == ui_host) {
            return adopted;
        }
    }
    return nil;
}

static BhMacAdoptedWindow *bh_mac_adopted_window(NSWindow *window) {
    if (window == nil) {
        return nil;
    }
    for (BhMacAdoptedWindow *adopted in bh_mac_adopted_windows()) {
        if (adopted->window == window) {
            return adopted;
        }
    }
    return nil;
}

uint64_t bh_mac_primary_ui_host(void) {
    NSArray<BhMacAdoptedWindow *> *adopted = bh_mac_adopted_windows();
    for (BhMacAdoptedWindow *candidate in adopted) {
        if ((candidate->flags & (BH_WINDOW_TOOL | BH_WINDOW_DIALOG)) == 0u) {
            return candidate->uiHost;
        }
    }
    BhMacAdoptedWindow *first = adopted.firstObject;
    return first != nil ? first->uiHost : 0u;
}

static NSWindow *bh_mac_chrome_window(uint64_t ui_host) {
    if (ui_host == 0u) {
        bh_common_set_error("window call needs a ui host");
        return nil;
    }
    NSWindow *window = g_probe_windows[@(ui_host)];
    if (window == nil) {
        window = (__bridge NSWindow *)blood_mac_nswindow(ui_host);
    }
    if (window == nil) {
        bh_common_set_error("ui host has no NSWindow or pkg/ui is not linked");
    }
    return window;
}

static NSView *bh_mac_pointer_view(NSWindow *window) {
    NSView *content = window.contentView;
    for (NSView *view in content.subviews.reverseObjectEnumerator) {
        if (!view.hidden && [view.layer isKindOfClass:CAMetalLayer.class]) {
            return view;
        }
    }
    return content;
}

static uint64_t bh_mac_ui_modifiers(NSEventModifierFlags flags) {
    uint64_t modifiers = 0u;
    if ((flags & NSEventModifierFlagCommand) != 0u) {
        modifiers |= 1u;
    }
    if ((flags & NSEventModifierFlagShift) != 0u) {
        modifiers |= 2u;
    }
    if ((flags & NSEventModifierFlagOption) != 0u) {
        modifiers |= 4u;
    }
    if ((flags & NSEventModifierFlagControl) != 0u) {
        modifiers |= 8u;
    }
    return modifiers;
}

static NSEvent *bh_mac_route_click(NSEvent *event) {
    BhMacAdoptedWindow *adopted = bh_mac_adopted_window(event.window);
    if (adopted == nil || (adopted->flags & BH_WINDOW_CONTEXT_CLICK) == 0u) {
        return event;
    }
    bool middle = event.type == NSEventTypeOtherMouseDown || event.type == NSEventTypeOtherMouseUp;
    if (middle && event.buttonNumber != BH_MAC_NS_BUTTON_MIDDLE) {
        return event;
    }
    bool pressed = event.type == NSEventTypeRightMouseDown || event.type == NSEventTypeOtherMouseDown;
    uint32_t button = middle ? BH_MAC_UI_BUTTON_MIDDLE : BH_MAC_UI_BUTTON_RIGHT;
    NSView *view = bh_mac_pointer_view(event.window);
    NSPoint point = [view convertPoint:event.locationInWindow fromView:nil];
    bool inside = NSPointInRect(point, view.bounds)
        && NSPointInRect(event.locationInWindow, event.window.contentLayoutRect);
    bool ends_routed_press = !pressed && (adopted->pressedButtons & button) != 0u;
    if (!inside && !ends_routed_press) {
        return event;
    }
    if (pressed) {
        adopted->pressedButtons |= button;
    } else {
        adopted->pressedButtons &= ~button;
    }
    if (!view.isFlipped) {
        point.y = NSHeight(view.bounds) - point.y;
    }
    double scale = blood_ui_ui_scale(adopted->uiHost);
    double units = BH_MAC_UI_UNITS_PER_POINT / (scale > 0.0 ? scale : 1.0);
    uint64_t mods = bh_mac_ui_modifiers(event.modifierFlags) | ((uint64_t)button << BH_MAC_UI_BUTTON_SHIFT);
    blood_ui_post_event(
        adopted->uiHost,
        pressed ? BH_MAC_UI_EVENT_DOWN : BH_MAC_UI_EVENT_UP,
        mods,
        lround(point.x * units),
        lround(point.y * units)
    );
    return nil;
}

static void bh_mac_click_monitor_sync(void) {
    bool wanted = false;
    for (BhMacAdoptedWindow *adopted in bh_mac_adopted_windows()) {
        wanted = wanted || (adopted->flags & BH_WINDOW_CONTEXT_CLICK) != 0u;
    }
    if (wanted && g_click_monitor == nil) {
        NSEventMask clicks = NSEventMaskRightMouseDown | NSEventMaskRightMouseUp
            | NSEventMaskOtherMouseDown | NSEventMaskOtherMouseUp;
        g_click_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:clicks
                                                               handler:^NSEvent *(NSEvent *event) {
                                                                   return bh_mac_route_click(event);
                                                               }];
    } else if (!wanted && g_click_monitor != nil) {
        [NSEvent removeMonitor:g_click_monitor];
        g_click_monitor = nil;
    }
}

static void bh_mac_detach_owner(NSWindow *window) {
    [window.parentWindow removeChildWindow:window];
}

static void bh_mac_forget_window(BhMacAdoptedWindow *adopted) {
    [NSNotificationCenter.defaultCenter removeObserver:adopted->closeObserver];
    adopted->closeObserver = nil;
    NSWindow *window = adopted->window;
    if (window != nil) {
        bh_mac_detach_owner(window);
        for (NSWindow *child in [window.childWindows copy]) {
            if (bh_mac_adopted_window(child) != nil) {
                [window removeChildWindow:child];
            }
        }
    }
    os_unfair_lock_lock(&g_adopted_lock);
    [g_adopted removeObjectIdenticalTo:adopted];
    os_unfair_lock_unlock(&g_adopted_lock);
    bh_mac_click_monitor_sync();
}

static void bh_mac_remember_window(uint64_t ui_host, NSWindow *window, uint32_t flags) {
    BhMacAdoptedWindow *adopted = [[BhMacAdoptedWindow alloc] init];
    adopted->window = window;
    adopted->uiHost = ui_host;
    adopted->flags = flags;
    __weak BhMacAdoptedWindow *closing = adopted;
    adopted->closeObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:NSWindowWillCloseNotification
                    object:window
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    BhMacAdoptedWindow *current = closing;
                    if (current != nil) {
                        bh_mac_forget_window(current);
                    }
                }];
    os_unfair_lock_lock(&g_adopted_lock);
    if (g_adopted == nil) {
        g_adopted = [NSMutableArray array];
    }
    [g_adopted addObject:adopted];
    os_unfair_lock_unlock(&g_adopted_lock);
}

uint32_t bh_window_adopt(uint64_t ui_host, uint32_t flags) {
    __block uint32_t adopted_now = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            NSWindow *window = bh_mac_chrome_window(ui_host);
            if (window == nil) {
                return;
            }
            BhMacAdoptedWindow *known = bh_mac_adopted_host(ui_host);
            if (known != nil && known->window != window) {
                bh_mac_forget_window(known);
                known = nil;
            }
            if (known != nil) {
                os_unfair_lock_lock(&g_adopted_lock);
                known->flags = flags;
                os_unfair_lock_unlock(&g_adopted_lock);
            } else {
                bh_mac_remember_window(ui_host, window, flags);
            }
            bh_mac_click_monitor_sync();
            adopted_now = 1u;
        }
    });
    return adopted_now;
}

uint32_t bh_window_release(uint64_t ui_host) {
    __block uint32_t released = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            BhMacAdoptedWindow *adopted = bh_mac_adopted_host(ui_host);
            if (adopted != nil) {
                bh_mac_forget_window(adopted);
                released = 1u;
            }
        }
    });
    return released;
}

static bool bh_mac_owner_is_valid(NSWindow *window, NSWindow *owner) {
    for (NSWindow *ancestor = owner; ancestor != nil; ancestor = ancestor.parentWindow) {
        if (ancestor == window) {
            bh_common_set_error("window owner would form a cycle");
            return false;
        }
    }
    return true;
}

static bool bh_mac_apply_owner(NSWindow *window, uint64_t owner_host) {
    if (owner_host == 0u) {
        bh_mac_detach_owner(window);
        return true;
    }
    NSWindow *owner = bh_mac_chrome_window(owner_host);
    if (owner == nil || !bh_mac_owner_is_valid(window, owner)) {
        return false;
    }
    if (window.parentWindow != owner) {
        bh_mac_detach_owner(window);
        [owner addChildWindow:window ordered:NSWindowAbove];
    }
    return true;
}

uint32_t bh_window_chrome(uint64_t ui_host, const BhWindowChrome *chrome) {
    if (chrome == NULL) {
        bh_common_set_error("window chrome needs a description");
        return 0u;
    }
    BhWindowChrome wanted = *chrome;
    __block uint32_t applied = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            NSWindow *window = bh_mac_chrome_window(ui_host);
            if (window == nil) {
                return;
            }
            if ((wanted.flags & BH_WINDOW_CHROME_OWNER) != 0u && !bh_mac_apply_owner(window, wanted.owner)) {
                return;
            }
            if ((wanted.flags & BH_WINDOW_CHROME_DARK) != 0u) {
                window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
            }
            applied = 1u;
        }
    });
    return applied;
}

uint32_t bh_window_frame(uint64_t ui_host, BhRect *out_screen_rect) {
    if (out_screen_rect == NULL) {
        bh_common_set_error("window frame needs an output rectangle");
        return 0u;
    }
    __block uint32_t measured = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            NSWindow *window = bh_mac_chrome_window(ui_host);
            NSScreen *primary = NSScreen.screens.firstObject;
            if (window == nil || primary == nil) {
                return;
            }
            NSRect frame = window.frame;
            *out_screen_rect = (BhRect){
                .x = (int32_t)lround(NSMinX(frame)),
                .y = (int32_t)lround(NSHeight(primary.frame) - NSMaxY(frame)),
                .w = (uint32_t)lround(NSWidth(frame)),
                .h = (uint32_t)lround(NSHeight(frame))
            };
            measured = 1u;
        }
    });
    return measured;
}

uint32_t bh_window_raise(uint64_t ui_host) {
    __block uint32_t raised = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            NSWindow *window = bh_mac_chrome_window(ui_host);
            if (window != nil) {
                [window deminiaturize:nil];
                [window makeKeyAndOrderFront:nil];
                raised = 1u;
            }
        }
    });
    return raised;
}

void bh_mac_chrome_close_all(void) {
    if (bh_mac_adopted_windows().count == 0u) {
        return;
    }
    bh_mac_on_main(^{
        @autoreleasepool {
            for (BhMacAdoptedWindow *adopted in bh_mac_adopted_windows()) {
                bh_mac_forget_window(adopted);
            }
        }
    });
}

uint32_t bh_mac_chrome_probe_open(uint64_t ui_host, uint32_t full_size_content) {
    bh_mac_on_main(^{
        @autoreleasepool {
            [NSApplication sharedApplication];
            NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
            if (full_size_content != 0u) {
                style |= NSWindowStyleMaskFullSizeContentView;
            }
            BhMacProbeWindow *window = [[BhMacProbeWindow alloc] initWithContentRect:NSMakeRect(120.0, 140.0, 320.0, 200.0)
                                                                           styleMask:style
                                                                             backing:NSBackingStoreBuffered
                                                                               defer:NO];
            window.releasedWhenClosed = NO;
            NSView *view = [[BhMacProbeContentView alloc] initWithFrame:window.contentView.bounds];
            view.layer = [CAMetalLayer layer];
            view.wantsLayer = YES;
            [window.contentView addSubview:view];
            if (g_probe_windows == nil) {
                g_probe_windows = [NSMutableDictionary dictionary];
            }
            g_probe_windows[@(ui_host)] = window;
        }
    });
    return 1u;
}

void bh_mac_chrome_probe_close(uint64_t ui_host) {
    bh_mac_on_main(^{
        @autoreleasepool {
            [g_probe_windows[@(ui_host)] close];
            [g_probe_windows removeObjectForKey:@(ui_host)];
        }
    });
}

uint32_t bh_mac_chrome_probe_click(uint64_t ui_host, uint32_t type, uint32_t button, int32_t from_left, int32_t from_top) {
    __block uint32_t consumed = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            BhMacProbeWindow *window = g_probe_windows[@(ui_host)];
            if (window == nil) {
                return;
            }
            uint64_t received = window->receivedClicks;
            NSEvent *plain = [NSEvent mouseEventWithType:(NSEventType)type
                                               location:NSMakePoint(from_left, NSHeight(window.frame) - from_top)
                                          modifierFlags:NSEventModifierFlagShift | NSEventModifierFlagOption
                                              timestamp:0.0
                                           windowNumber:window.windowNumber
                                                context:nil
                                            eventNumber:0
                                             clickCount:1
                                               pressure:1.0f];
            CGEventRef numbered = CGEventCreateCopy(plain.CGEvent);
            CGEventSetIntegerValueField(numbered, kCGMouseEventButtonNumber, button);
            [NSApp sendEvent:[NSEvent eventWithCGEvent:numbered]];
            CFRelease(numbered);
            consumed = window->receivedClicks == received ? 1u : 0u;
        }
    });
    return consumed;
}

uint32_t bh_mac_chrome_probe_state(uint64_t ui_host, uint64_t owner_host) {
    __block uint32_t state = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            NSWindow *window = g_probe_windows[@(ui_host)];
            NSWindow *owner = g_probe_windows[@(owner_host)];
            uint32_t dark = [window.appearance.name isEqualToString:NSAppearanceNameDarkAqua] ? 1u : 0u;
            uint32_t owned = owner != nil && window.parentWindow == owner ? 2u : 0u;
            uint32_t visible = window.visible ? 4u : 0u;
            uint32_t monitored = g_click_monitor != nil ? 8u : 0u;
            state = dark | owned | visible | monitored;
        }
    });
    return state;
}

uint32_t bh_mac_chrome_probe_title_height(uint64_t ui_host) {
    __block uint32_t height = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            NSWindow *window = g_probe_windows[@(ui_host)];
            height = window != nil ? (uint32_t)lround(NSHeight(window.frame) - NSMaxY(window.contentLayoutRect)) : 0u;
        }
    });
    return height;
}

uint64_t bh_mac_chrome_probe_post(uint64_t *host, uint64_t *kind, uint64_t *mods, int64_t *a, int64_t *b) {
    __block BhMacUiPost snapshot;
    bh_mac_on_main(^{
        snapshot = g_unlinked_post;
    });
    *host = snapshot.host;
    *kind = snapshot.kind;
    *mods = snapshot.mods;
    *a = snapshot.a;
    *b = snapshot.b;
    return snapshot.count;
}
