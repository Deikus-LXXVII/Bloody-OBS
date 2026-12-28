#import "mac_internal.h"

#define BH_MAC_UI_EVENT_WAKE 0x4001ull
#define BH_MAC_TRAY_ICON_EDGE 16.0
#define BH_MAC_UTF8_LONGEST_TAIL 3u

uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

static void bh_mac_tray_emit(uint32_t action, uint64_t item) {
    bh_mac_push_event(BH_EV_TRAY, action, item, 0u, 0u);
    uint64_t ui_host = bh_mac_primary_ui_host();
    if (ui_host != 0u) {
        blood_ui_post_event(ui_host, BH_MAC_UI_EVENT_WAKE, 0ull, -1, 0);
    }
}

@interface BhMacTray : NSObject {
@public
    NSStatusItem *statusItem;
}
- (void)iconClicked:(id)sender;
- (void)itemSelected:(NSMenuItem *)sender;
@end

@implementation BhMacTray
- (void)iconClicked:(id)sender {
    (void)sender;
    bh_mac_tray_emit(BH_TRAY_ACTION_CLICK, 0u);
}
- (void)itemSelected:(NSMenuItem *)sender {
    bh_mac_tray_emit(BH_TRAY_ACTION_MENU_ITEM, (uint64_t)sender.tag);
}
@end

static BhMacTray *g_tray;
static _Atomic bool g_tray_open;

static NSString *bh_mac_tray_text(const uint8_t *utf8, size_t length) {
    for (size_t dropped = 0u; dropped <= BH_MAC_UTF8_LONGEST_TAIL && dropped <= length; ++dropped) {
        NSString *text = [[NSString alloc] initWithBytes:utf8 length:length - dropped encoding:NSUTF8StringEncoding];
        if (text != nil) {
            return text;
        }
    }
    return @"";
}

static NSImage *bh_mac_tray_icon(void) {
    NSImage *icon = [NSImage imageWithSize:NSMakeSize(BH_MAC_TRAY_ICON_EDGE, BH_MAC_TRAY_ICON_EDGE)
                                   flipped:NO
                            drawingHandler:^BOOL(NSRect bounds) {
                                [NSColor.blackColor set];
                                NSBezierPath *rim = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(bounds, 1.75, 1.75)];
                                rim.lineWidth = 1.5;
                                [rim stroke];
                                NSPoint center = NSMakePoint(NSMidX(bounds), NSMidY(bounds));
                                for (int blade = 0; blade < 3; ++blade) {
                                    CGFloat start = 90.0 + 120.0 * blade;
                                    NSBezierPath *lens = [NSBezierPath bezierPath];
                                    [lens appendBezierPathWithArcWithCenter:center radius:3.25 startAngle:start endAngle:start + 80.0];
                                    lens.lineWidth = 2.5;
                                    [lens stroke];
                                }
                                return YES;
                            }];
    icon.template = YES;
    return icon;
}

uint32_t bh_tray_open(const uint8_t *tooltip_utf8, size_t tooltip_len) {
    if (tooltip_utf8 == NULL || tooltip_len == 0u) {
        bh_common_set_error("tray needs a tooltip");
        return 0u;
    }
    __block uint32_t opened = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            if (g_tray == nil) {
                [NSApplication sharedApplication];
                BhMacTray *tray = [[BhMacTray alloc] init];
                tray->statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
                NSStatusBarButton *button = tray->statusItem.button;
                if (button == nil) {
                    bh_common_set_error("the system status bar refused a status item");
                    return;
                }
                button.image = bh_mac_tray_icon();
                button.target = tray;
                button.action = @selector(iconClicked:);
                g_tray = tray;
                atomic_store(&g_tray_open, true);
            }
            g_tray->statusItem.button.toolTip = bh_mac_tray_text(tooltip_utf8, tooltip_len);
            opened = 1u;
        }
    });
    return opened;
}

static NSMenuItem *bh_mac_tray_menu_item(const BhTrayItem *item, BhMacTray *tray) {
    if ((item->flags & BH_TRAY_ITEM_SEPARATOR) != 0u) {
        return [NSMenuItem separatorItem];
    }
    NSString *title = bh_mac_tray_text(item->label, strnlen((const char *)item->label, sizeof(item->label)));
    NSMenuItem *entry = [[NSMenuItem alloc] initWithTitle:title action:@selector(itemSelected:) keyEquivalent:@""];
    entry.target = tray;
    entry.tag = (NSInteger)item->id;
    entry.enabled = (item->flags & BH_TRAY_ITEM_DISABLED) == 0u;
    entry.state = (item->flags & BH_TRAY_ITEM_CHECKED) != 0u ? NSControlStateValueOn : NSControlStateValueOff;
    return entry;
}

uint32_t bh_tray_update(const BhTrayItem *items, size_t count) {
    if (!atomic_load(&g_tray_open) || (items == NULL && count != 0u)) {
        bh_common_set_error("tray update needs an open tray and its items");
        return 0u;
    }
    __block uint32_t updated = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            if (g_tray == nil) {
                return;
            }
            NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
            menu.autoenablesItems = NO;
            for (size_t index = 0u; index < count; ++index) {
                [menu addItem:bh_mac_tray_menu_item(&items[index], g_tray)];
            }
            g_tray->statusItem.menu = count != 0u ? menu : nil;
            updated = 1u;
        }
    });
    return updated;
}

void bh_tray_close(void) {
    if (!atomic_load(&g_tray_open)) {
        return;
    }
    bh_mac_on_main(^{
        @autoreleasepool {
            if (g_tray != nil) {
                g_tray->statusItem.menu = nil;
                [NSStatusBar.systemStatusBar removeStatusItem:g_tray->statusItem];
                g_tray = nil;
                atomic_store(&g_tray_open, false);
            }
        }
    });
}

uint64_t bh_mac_tray_probe_count(void) {
    __block uint64_t count = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            count = g_tray != nil ? (uint64_t)g_tray->statusItem.menu.numberOfItems : 0u;
        }
    });
    return count;
}

uint32_t bh_mac_tray_probe_icon(void) {
    __block uint32_t width = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            NSImage *icon = g_tray != nil ? g_tray->statusItem.button.image : nil;
            width = icon.template && icon.TIFFRepresentation != nil ? (uint32_t)icon.size.width : 0u;
        }
    });
    return width;
}

uint32_t bh_mac_tray_probe_item(uint64_t index, uint64_t *title_bytes) {
    __block uint32_t flags = 0u;
    __block uint64_t bytes = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            if (g_tray == nil || g_tray->statusItem.menu == nil) {
                return;
            }
            NSMenuItem *item = [g_tray->statusItem.menu itemAtIndex:(NSInteger)index];
            bytes = [item.title lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
            uint32_t separator = item.separatorItem ? BH_TRAY_ITEM_SEPARATOR : 0u;
            uint32_t disabled = !item.separatorItem && !item.enabled ? BH_TRAY_ITEM_DISABLED : 0u;
            uint32_t checked = item.state == NSControlStateValueOn ? BH_TRAY_ITEM_CHECKED : 0u;
            flags = separator | disabled | checked;
        }
    });
    if (title_bytes != NULL) {
        *title_bytes = bytes;
    }
    return flags;
}

void bh_mac_tray_probe_select(uint64_t index) {
    bh_mac_on_main(^{
        @autoreleasepool {
            if (g_tray != nil && g_tray->statusItem.menu != nil) {
                [g_tray->statusItem.menu performActionForItemAtIndex:(NSInteger)index];
            }
        }
    });
}

void bh_mac_tray_probe_click(void) {
    bh_mac_on_main(^{
        @autoreleasepool {
            if (g_tray != nil) {
                [g_tray->statusItem.button performClick:nil];
            }
        }
    });
}
