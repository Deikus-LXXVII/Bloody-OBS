#import "mac_internal.h"

__attribute__((weak)) void *blood_mac_nswindow(uint64_t host) {
    (void)host;
    return NULL;
}

@implementation BhMacPreview
@end

static NSWindow *bh_mac_ui_window(uint64_t ui_host) {
    void *window = blood_mac_nswindow(ui_host);
    return window != NULL ? (__bridge NSWindow *)window : nil;
}

static NSView *bh_mac_ui_metal_view(NSView *content) {
    for (NSView *view in content.subviews.reverseObjectEnumerator) {
        if ([view.layer isKindOfClass:CAMetalLayer.class]) {
            return view;
        }
    }
    return nil;
}

static void bh_mac_preview_sighted(BhMacPreview *preview, bool seen) {
    uint32_t unseen = seen ? 0u : 1u;
    if (atomic_exchange_explicit(&preview->unseen, unseen, memory_order_acq_rel) > unseen) {
        bh_mac_announce_preview_return();
    }
}

static void bh_mac_preview_look(BhMacPreview *preview) {
    NSWindow *window = preview->window;
    if (window != nil) {
        bh_mac_preview_sighted(preview, (window.occlusionState & NSWindowOcclusionStateVisible) != 0u);
    }
}

static void bh_mac_preview_follow_window(BhMacPreview *preview) {
    __weak BhMacPreview *followed = preview;
    preview->occlusionObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:NSWindowDidChangeOcclusionStateNotification
                    object:preview->window
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    BhMacPreview *current = followed;
                    if (current != nil) {
                        bh_mac_preview_look(current);
                    }
                }];
    bh_mac_preview_look(preview);
}

static void bh_mac_preview_detach(BhMacPreview *preview) {
    if (preview->occlusionObserver != nil) {
        [NSNotificationCenter.defaultCenter removeObserver:preview->occlusionObserver];
        preview->occlusionObserver = nil;
    }
    [preview->view removeFromSuperview];
    preview->view = nil;
    preview->window = nil;
}

static void bh_mac_place_preview(BhMacPreview *preview, const BhRect *rect) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CGFloat scale = preview->window != nil ? preview->window.backingScaleFactor : 1.0;
    CGRect frame = CGRectMake(rect->x / scale, rect->y / scale, rect->w / scale, rect->h / scale);
    if (preview->view != nil) {
        NSView *parent = preview->view.superview;
        if (!parent.isFlipped) {
            frame.origin.y = parent.bounds.size.height - frame.origin.y - frame.size.height;
        }
        preview->view.frame = frame;
    } else {
        preview->layer.frame = frame;
    }
    preview->layer.contentsScale = scale;
    preview->layer.drawableSize = CGSizeMake(rect->w, rect->h);
    [CATransaction commit];
}

uint64_t bh_preview_open(uint64_t ui_host, const BhRect *rect_px) {
    if (rect_px == NULL || rect_px->w == 0u || rect_px->h == 0u || bh_mac_device() == nil) {
        bh_common_set_error("preview needs a non-empty rectangle and a Metal device");
        return 0u;
    }
    BhRect rect = *rect_px;
    __block uint64_t handle = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            BhMacPreview *preview = [[BhMacPreview alloc] init];
            CAMetalLayer *layer = [CAMetalLayer layer];
            layer.device = bh_mac_device();
            layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            layer.opaque = YES;
            layer.maximumDrawableCount = 3;
            preview->layer = layer;
            if (ui_host != 0u) {
                preview->window = bh_mac_ui_window(ui_host);
                if (preview->window == nil) {
                    bh_common_set_error("ui host has no NSWindow or pkg/ui is not linked");
                    return;
                }
                NSView *view = [[NSView alloc] initWithFrame:NSZeroRect];
                view.layer = layer;
                view.wantsLayer = YES;
                NSView *content = preview->window.contentView;
                NSView *ui_view = bh_mac_ui_metal_view(content);
                [content addSubview:view positioned:ui_view != nil ? NSWindowBelow : NSWindowAbove relativeTo:ui_view];
                preview->view = view;
                bh_mac_preview_follow_window(preview);
            }
            atomic_store_explicit(&preview->visible, 1u, memory_order_release);
            bh_mac_place_preview(preview, &rect);
            handle = bh_mac_register(preview);
        }
    });
    return handle;
}

uint32_t bh_preview_place(uint64_t preview, const BhRect *rect_px, uint32_t visible) {
    @autoreleasepool {
        BhMacPreview *found = bh_mac_lookup(preview, BhMacPreview.class);
        if (found == nil || rect_px == NULL || rect_px->w == 0u || rect_px->h == 0u) {
            return 0u;
        }
        BhRect rect = *rect_px;
        bh_mac_on_main(^{
            uint32_t was_visible = atomic_exchange_explicit(&found->visible, visible != 0u ? 1u : 0u, memory_order_acq_rel);
            found->view.hidden = visible == 0u;
            bh_mac_place_preview(found, &rect);
            if (was_visible == 0u && visible != 0u) {
                bh_mac_announce_preview_return();
            }
        });
        return 1u;
    }
}

uint32_t bh_preview_shown(uint64_t preview) {
    @autoreleasepool {
        BhMacPreview *found = bh_mac_lookup(preview, BhMacPreview.class);
        if (found == nil) {
            return 1u;
        }
        bool on_screen = atomic_load_explicit(&found->visible, memory_order_acquire) != 0u && atomic_load_explicit(&found->unseen, memory_order_acquire) == 0u;
        return on_screen ? 1u : 0u;
    }
}

uint32_t bh_preview_seen(uint64_t preview) {
    @autoreleasepool {
        BhMacPreview *found = bh_mac_lookup(preview, BhMacPreview.class);
        if (found == nil || atomic_load_explicit(&found->unseen, memory_order_acquire) == 0u) {
            return 1u;
        }
        bh_mac_on_main(^{
            bh_mac_preview_look(found);
        });
        return atomic_load_explicit(&found->unseen, memory_order_acquire) != 0u ? 0u : 1u;
    }
}

void bh_preview_close(uint64_t preview) {
    BhMacPreview *found = bh_mac_claim(preview, BhMacPreview.class);
    if (found == nil) {
        return;
    }
    bh_mac_on_main(^{
        bh_mac_preview_detach(found);
    });
}

void bh_mac_preview_close_all(void) {
    NSArray *previews = bh_mac_objects(BhMacPreview.class);
    if (previews.count == 0u) {
        return;
    }
    bh_mac_on_main(^{
        for (BhMacPreview *preview in previews) {
            bh_mac_preview_detach(preview);
        }
    });
}
