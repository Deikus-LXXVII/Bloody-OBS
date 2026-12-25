#import <WebKit/WebKit.h>
#include <string.h>
#import "mac_internal.h"

#define BH_MAC_WEB_SURFACES 4u
#define BH_MAC_OFFSCREEN_ORIGIN (-20000.0)

@interface BhMacWebView : NSObject <WKNavigationDelegate, WKScriptMessageHandler> {
@public
    uint64_t view;
    uint32_t width;
    uint32_t height;
    BhWebHost host;
    NSWindow *window;
    WKWebView *web;
    CARenderer *renderer;
    id<MTLCommandQueue> commands;
    IOSurfaceRef surfaces[BH_MAC_WEB_SURFACES];
    id<MTLTexture> targets[BH_MAC_WEB_SURFACES];
    _Atomic uint32_t busy[BH_MAC_WEB_SURFACES];
    _Atomic int32_t latest;
    NSString *css;
}
- (void)installScripts;
- (void)attachRendererAfterPaint;
- (void)renderAtTime:(uint64_t)targetNs;
- (void)close;
@end

@interface BhMacScriptProxy : NSObject <WKScriptMessageHandler> {
@public
    __weak BhMacWebView *owner;
}
@end

@implementation BhMacScriptProxy
- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    [owner userContentController:controller didReceiveScriptMessage:message];
}
@end

static void bh_mac_web_emit(BhMacWebView *view, uint32_t code, NSString *text) {
    if (view->host.event == NULL) {
        return;
    }
    NSData *bytes = [text dataUsingEncoding:NSUTF8StringEncoding];
    view->host.event(view->host.ctx, view->view, BH_EV_WEB_STATE, code, bytes.bytes, bytes.length);
}

static NSString *bh_mac_css_script(NSString *css) {
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:@[css] options:0 error:nil];
    NSString *literal = [[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding];
    return [NSString stringWithFormat:
        @"(()=>{let s=document.getElementById('bloody-css');if(!s){s=document.createElement('style');s.id='bloody-css';"
         "(document.head||document.documentElement).appendChild(s);}s.textContent=%@[0];})()",
        literal];
}

@implementation BhMacWebView
- (void)installScripts {
    WKUserContentController *controller = web.configuration.userContentController;
    [controller removeAllUserScripts];
    if (css.length > 0) {
        [controller addUserScript:[[WKUserScript alloc] initWithSource:bh_mac_css_script(css)
                                                         injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                      forMainFrameOnly:YES]];
    }
}

- (void)attachRendererAfterPaint {
    __weak BhMacWebView *pending = self;
    [web callAsyncJavaScript:@"await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))"
                   arguments:nil
                     inFrame:nil
              inContentWorld:WKContentWorld.defaultClientWorld
           completionHandler:^(id result, NSError *error) {
        BhMacWebView *ready = pending;
        if (ready != nil && ready->renderer != nil && ready->renderer.layer == nil) {
            ready->renderer.layer = ready->web.layer;
        }
    }];
}

- (void)webView:(WKWebView *)webView didCommitNavigation:(WKNavigation *)navigation {
    [self attachRendererAfterPaint];
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    bh_mac_web_emit(self, BH_MAC_WEB_EVENT_MESSAGE, [message.body description]);
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    [self attachRendererAfterPaint];
    bh_mac_web_emit(self, BH_MAC_WEB_EVENT_LOADED, @"");
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    bh_mac_web_emit(self, BH_MAC_WEB_EVENT_FAILED, error.localizedDescription);
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    bh_mac_web_emit(self, BH_MAC_WEB_EVENT_FAILED, error.localizedDescription);
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    bh_mac_web_emit(self, BH_MAC_WEB_EVENT_CRASHED, @"");
}

- (int32_t)freeSurface {
    int32_t newest = atomic_load_explicit(&latest, memory_order_acquire);
    for (uint32_t index = 0; index < BH_MAC_WEB_SURFACES; ++index) {
        if ((int32_t)index != newest && atomic_load_explicit(&busy[index], memory_order_acquire) == 0u
            && !IOSurfaceIsInUse(surfaces[index])) {
            return (int32_t)index;
        }
    }
    return -1;
}

- (void)renderAtTime:(uint64_t)targetNs {
    int32_t slot = [self freeSurface];
    if (slot < 0 || renderer.layer == nil) {
        return;
    }
    atomic_store_explicit(&busy[slot], 1u, memory_order_release);

    MTLRenderPassDescriptor *clear = [MTLRenderPassDescriptor renderPassDescriptor];
    clear.colorAttachments[0].texture = targets[slot];
    clear.colorAttachments[0].loadAction = MTLLoadActionClear;
    clear.colorAttachments[0].storeAction = MTLStoreActionStore;
    clear.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    id<MTLCommandBuffer> before = [commands commandBuffer];
    [[before renderCommandEncoderWithDescriptor:clear] endEncoding];
    [before commit];

    [CATransaction flush];
    [renderer setDestination:targets[slot]];
    [renderer beginFrameAtTime:CACurrentMediaTime() timeStamp:NULL];
    [renderer addUpdateRect:renderer.bounds];
    [renderer render];
    [renderer endFrame];

    id<MTLCommandBuffer> after = [commands commandBuffer];
    BhMacWebView *owner = self;
    [after addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (completed.status == MTLCommandBufferStatusCompleted && owner->host.frame != NULL) {
            atomic_store_explicit(&owner->latest, slot, memory_order_release);
            BhSurface surface = {
                .kind = BH_SURFACE_IOSURFACE,
                .format = kCVPixelFormatType_32BGRA,
                .handle = IOSurfaceGetID(owner->surfaces[slot]),
                .w = owner->width,
                .h = owner->height,
                .flags = BH_MAC_FRAME_PREMULTIPLIED | BH_MAC_FRAME_FLIP_Y
            };
            owner->host.frame(owner->host.ctx, owner->view, &surface, targetNs);
        }
        atomic_store_explicit(&owner->busy[slot], 0u, memory_order_release);
    }];
    [after commit];
}

- (void)close {
    renderer.layer = nil;
    renderer = nil;
    web.navigationDelegate = nil;
    [web.configuration.userContentController removeScriptMessageHandlerForName:@"bloody"];
    [web stopLoading];
    [window orderOut:nil];
    window.contentView = nil;
    web = nil;
    window = nil;
}

- (void)dealloc {
    for (uint32_t index = 0; index < BH_MAC_WEB_SURFACES; ++index) {
        if (surfaces[index] != NULL) {
            CFRelease(surfaces[index]);
        }
    }
}
@end

static BhWebHost g_engine_host;
static uint64_t g_next_view = 1u;
static NSMutableDictionary<NSNumber *, BhMacWebView *> *g_views;

static bool bh_mac_web_allocate_surfaces(BhMacWebView *view) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:view->width
                                                                                         height:view->height
                                                                                      mipmapped:NO];
    descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    NSDictionary *properties = @{
        (__bridge NSString *)kIOSurfaceWidth: @(view->width),
        (__bridge NSString *)kIOSurfaceHeight: @(view->height),
        (__bridge NSString *)kIOSurfaceBytesPerElement: @4,
        (__bridge NSString *)kIOSurfacePixelFormat: @(kCVPixelFormatType_32BGRA)
    };
    for (uint32_t index = 0; index < BH_MAC_WEB_SURFACES; ++index) {
        view->surfaces[index] = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
        if (view->surfaces[index] == NULL) {
            return false;
        }
        view->targets[index] = [bh_mac_device() newTextureWithDescriptor:descriptor iosurface:view->surfaces[index] plane:0];
        if (view->targets[index] == nil) {
            return false;
        }
    }
    return true;
}

static void bh_mac_web_prepare_application(void) {
    if (NSApp == nil) {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        [NSApp finishLaunching];
    }
}

static void bh_mac_web_keep_rendering_offscreen(BhMacWebView *view) {
    SEL occlusion = NSSelectorFromString(@"_setWindowOcclusionDetectionEnabled:");
    if ([view->web respondsToSelector:occlusion]) {
        ((void (*)(id, SEL, BOOL))[view->web methodForSelector:occlusion])(view->web, occlusion, NO);
        [view->window setFrameOrigin:NSMakePoint(BH_MAC_OFFSCREEN_ORIGIN, BH_MAC_OFFSCREEN_ORIGIN)];
    } else {
        view->window.level = CGWindowLevelForKey(kCGDesktopWindowLevelKey) - 1;
        [view->window setFrameOrigin:NSZeroPoint];
    }
}

static BOOL bh_mac_web_load(BhMacWebView *view, const uint8_t *url, size_t url_len) {
    NSString *text = [[NSString alloc] initWithBytes:url length:url_len encoding:NSUTF8StringEncoding];
    NSURL *address = text.length > 0 ? [NSURL URLWithString:text] : nil;
    if (address == nil) {
        return NO;
    }
    if (address.isFileURL) {
        [view->web loadFileURL:address allowingReadAccessToURL:address.URLByDeletingLastPathComponent];
    } else {
        [view->web loadRequest:[NSURLRequest requestWithURL:address]];
    }
    return YES;
}

static uint64_t bh_mac_engine_open(const BhWebDesc *desc, const uint8_t *url, size_t url_len) {
    if (desc == NULL || desc->w == 0u || desc->h == 0u || desc->w > 8192u || desc->h > 8192u || bh_mac_device() == nil) {
        return 0u;
    }
    __block uint64_t opened = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            bh_mac_web_prepare_application();
            BhMacWebView *view = [[BhMacWebView alloc] init];
            view->width = desc->w;
            view->height = desc->h;
            view->host = g_engine_host;
            atomic_store_explicit(&view->latest, -1, memory_order_relaxed);
            if (!bh_mac_web_allocate_surfaces(view)) {
                return;
            }
            NSRect frame = NSMakeRect(0, 0, desc->w, desc->h);
            WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
            configuration.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
            BhMacScriptProxy *proxy = [[BhMacScriptProxy alloc] init];
            proxy->owner = view;
            [configuration.userContentController addScriptMessageHandler:proxy name:@"bloody"];
            view->web = [[WKWebView alloc] initWithFrame:frame configuration:configuration];
            [view->web setValue:@NO forKey:@"drawsBackground"];
            view->web.underPageBackgroundColor = NSColor.clearColor;
            view->web.navigationDelegate = view;
            view->window = [[NSWindow alloc] initWithContentRect:frame
                                                       styleMask:NSWindowStyleMaskBorderless
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
            view->window.releasedWhenClosed = NO;
            view->window.opaque = NO;
            view->window.backgroundColor = NSColor.clearColor;
            view->window.hasShadow = NO;
            view->window.ignoresMouseEvents = YES;
            view->window.excludedFromWindowsMenu = YES;
            view->window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces
                | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
            view->window.contentView = view->web;
            bh_mac_web_keep_rendering_offscreen(view);
            [view->window orderFrontRegardless];

            view->commands = [bh_mac_device() newCommandQueue];
            view->renderer = [CARenderer rendererWithMTLTexture:view->targets[0]
                                                        options:@{kCARendererMetalCommandQueue: view->commands}];
            view->renderer.bounds = frame;

            if (!bh_mac_web_load(view, url, url_len)) {
                [view close];
                return;
            }
            view->view = g_next_view++;
            if (g_views == nil) {
                g_views = [NSMutableDictionary dictionary];
            }
            g_views[@(view->view)] = view;
            opened = view->view;
        }
    });
    return opened;
}

static void bh_mac_web_probe_alpha(BhMacWebView *view) {
    int32_t slot = atomic_load_explicit(&view->latest, memory_order_acquire);
    if (slot < 0) {
        return;
    }
    IOSurfaceRef surface = view->surfaces[slot];
    IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL);
    const uint8_t *base = IOSurfaceGetBaseAddress(surface);
    size_t stride = IOSurfaceGetBytesPerRow(surface);
    uint64_t transparent = 0;
    uint64_t translucent = 0;
    for (uint32_t row = 0; row < view->height; ++row) {
        for (uint32_t column = 0; column < view->width; ++column) {
            uint8_t alpha = base[row * stride + column * 4u + 3u];
            transparent += alpha == 0u ? 1u : 0u;
            translucent += alpha > 0u && alpha < 255u ? 1u : 0u;
        }
    }
    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
    bh_mac_count_readback((uint64_t)view->width * view->height * 4u);
    uint64_t counts[2] = {transparent, translucent};
    if (view->host.event != NULL) {
        view->host.event(view->host.ctx, view->view, BH_EV_WEB_STATE, BH_MAC_WEB_EVENT_ALPHA,
                         (const uint8_t *)counts, sizeof(counts));
    }
}

static uint32_t bh_mac_engine_command(uint64_t view_id, uint32_t op, const uint8_t *arg, size_t len) {
    __block uint32_t accepted = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            BhMacWebView *view = g_views[@(view_id)];
            if (view == nil) {
                return;
            }
            NSString *text = len > 0 ? [[NSString alloc] initWithBytes:arg length:len encoding:NSUTF8StringEncoding] : @"";
            accepted = 1u;
            switch (op) {
                case BH_MAC_WEB_LOAD_URL:
                    accepted = bh_mac_web_load(view, arg, len) ? 1u : 0u;
                    break;
                case BH_MAC_WEB_RELOAD:
                    [view->web reload];
                    break;
                case BH_MAC_WEB_SET_CSS:
                    view->css = text;
                    [view installScripts];
                    [view->web evaluateJavaScript:bh_mac_css_script(text ?: @"") completionHandler:nil];
                    break;
                case BH_MAC_WEB_EVAL_JS:
                    [view->web evaluateJavaScript:text ?: @"" completionHandler:nil];
                    break;
                case BH_MAC_WEB_PROBE_ALPHA:
                    bh_mac_web_probe_alpha(view);
                    break;
                default:
                    accepted = 0u;
                    break;
            }
        }
    });
    return accepted;
}

static uint32_t bh_mac_engine_input(uint64_t view_id, const BhInput *event) {
    (void)view_id;
    (void)event;
    return 0u;
}

static uint32_t bh_mac_engine_tick(uint64_t view_id, uint64_t target_ns) {
    __block uint32_t rendered = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            BhMacWebView *view = g_views[@(view_id)];
            if (view != nil) {
                [view renderAtTime:target_ns];
                rendered = 1u;
            }
        }
    });
    return rendered;
}

static void bh_mac_engine_close(uint64_t view_id) {
    bh_mac_on_main(^{
        @autoreleasepool {
            [g_views[@(view_id)] close];
            [g_views removeObjectForKey:@(view_id)];
        }
    });
}

static void bh_mac_engine_shutdown(void) {
    bh_mac_on_main(^{
        for (NSNumber *view_id in g_views.allKeys) {
            bh_mac_engine_close(view_id.unsignedLongLongValue);
        }
    });
}

uint32_t bh_web_engine_entry(const BhWebHost *host, BhWebEngine *out) {
    if (host == NULL || out == NULL || host->abi != BH_ABI_VERSION) {
        return 0u;
    }
    g_engine_host = *host;
    *out = (BhWebEngine){
        .abi = BH_ABI_VERSION,
        .engine = BH_ENGINE_WEBKIT,
        .open = bh_mac_engine_open,
        .command = bh_mac_engine_command,
        .input = bh_mac_engine_input,
        .tick = bh_mac_engine_tick,
        .close = bh_mac_engine_close,
        .shutdown = bh_mac_engine_shutdown
    };
    return 1u;
}

static BhWebEngine g_engine;
static NSMutableDictionary<NSNumber *, NSNumber *> *g_source_views;
static NSMutableDictionary<NSNumber *, NSNumber *> *g_view_sources;

static void bh_mac_web_frame(void *context, uint64_t view, const BhSurface *surface, uint64_t pts_ns) {
    (void)context;
    @autoreleasepool {
        NSNumber *source_handle = nil;
        @synchronized(g_view_sources) {
            source_handle = g_view_sources[@(view)];
        }
        BhMacSource *source = source_handle != nil ? bh_mac_source_find(source_handle.unsignedLongLongValue) : nil;
        IOSurfaceRef shared = source != nil ? IOSurfaceLookup((IOSurfaceID)surface->handle) : NULL;
        if (shared == NULL) {
            return;
        }
        CVPixelBufferRef buffer = NULL;
        if (CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, shared, NULL, &buffer) == kCVReturnSuccess) {
            [source publishPixelBuffer:buffer ptsNs:pts_ns flags:surface->flags];
            CVPixelBufferRelease(buffer);
        }
        CFRelease(shared);
    }
}

static void bh_mac_web_event(void *context, uint64_t view, uint32_t kind, uint32_t code, const uint8_t *text, size_t len) {
    (void)context;
    NSNumber *source_handle = nil;
    @synchronized(g_view_sources) {
        source_handle = g_view_sources[@(view)];
    }
    uint64_t counts[2] = {len, 0u};
    if (code == BH_MAC_WEB_EVENT_ALPHA && len == sizeof(counts)) {
        memcpy(counts, text, sizeof(counts));
    }
    bh_mac_push_event(kind, code, source_handle.unsignedLongLongValue, counts[0], counts[1]);
}

static const BhWebHost *bh_mac_engine_host(void) {
    static BhWebHost host;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        host = (BhWebHost){
            .abi = BH_ABI_VERSION,
            .frame = bh_mac_web_frame,
            .event = bh_mac_web_event,
            .now_ns = bh_now_ns
        };
    });
    return &host;
}

static bool bh_mac_web_engine_ready(void) {
    static dispatch_once_t once;
    static bool ready = false;
    dispatch_once(&once, ^{
        g_source_views = [NSMutableDictionary dictionary];
        g_view_sources = [NSMutableDictionary dictionary];
        ready = bh_web_engine_entry(bh_mac_engine_host(), &g_engine) != 0u;
    });
    return ready;
}

uint32_t bh_web_engine_load(uint32_t engine, const uint8_t *library_path, size_t len) {
    (void)library_path;
    (void)len;
    if (engine != BH_ENGINE_WEBKIT) {
        bh_common_set_error("only the built-in WebKit engine is available on the macOS host");
        return 0u;
    }
    return bh_mac_web_engine_ready() ? 1u : 0u;
}

static dispatch_source_t bh_mac_web_refresh_timer(uint64_t view, uint32_t fps) {
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, dispatch_get_main_queue());
    uint64_t interval = BH_MAC_NS_PER_SECOND / fps;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval), interval, NSEC_PER_MSEC / 2u);
    dispatch_source_set_event_handler(timer, ^{
        g_engine.tick(view, bh_now_ns());
    });
    return timer;
}

uint64_t bh_web_open(const BhWebDesc *desc, const uint8_t *url, size_t url_len) {
    @autoreleasepool {
        if (desc == NULL || url == NULL || (desc->engine != 0u && desc->engine != BH_ENGINE_WEBKIT)
            || !bh_mac_web_engine_ready()) {
            bh_common_set_error("web source needs a URL and the WebKit engine");
            return 0u;
        }
        uint64_t view = g_engine.open(desc, url, url_len);
        if (view == 0u) {
            bh_common_set_error("WebKit could not open the web source");
            return 0u;
        }
        BhMacSource *source = bh_mac_source_create(BH_SRC_WEB);
        if (source == nil) {
            g_engine.close(view);
            return 0u;
        }
        uint64_t handle = source->handle;
        @synchronized(g_view_sources) {
            g_view_sources[@(view)] = @(handle);
            g_source_views[@(handle)] = @(view);
        }
        dispatch_source_t timer = bh_mac_web_refresh_timer(view, desc->fps != 0u ? desc->fps : 60u);
        __block BOOL running = YES;
        source->activeHandler = ^(BOOL active) {
            if (active == running) {
                return;
            }
            running = active;
            if (active) {
                dispatch_resume(timer);
            } else {
                dispatch_suspend(timer);
            }
        };
        source->closeHandler = ^{
            if (!running) {
                dispatch_resume(timer);
            }
            dispatch_source_cancel(timer);
            g_engine.close(view);
            @synchronized(g_view_sources) {
                [g_view_sources removeObjectForKey:@(view)];
                [g_source_views removeObjectForKey:@(handle)];
            }
            bh_mac_activity_release();
        };
        bh_mac_activity_retain();
        dispatch_resume(timer);
        return handle;
    }
}

static uint64_t bh_mac_view_for_source(uint64_t source) {
    @synchronized(g_view_sources) {
        return g_source_views[@(source)].unsignedLongLongValue;
    }
}

uint32_t bh_web_command(uint64_t source, uint32_t op, const uint8_t *arg, size_t len) {
    @autoreleasepool {
        if (!bh_mac_web_engine_ready()) {
            return 0u;
        }
        uint64_t view = bh_mac_view_for_source(source);
        return view != 0u ? g_engine.command(view, op, arg, len) : 0u;
    }
}

uint32_t bh_web_input(uint64_t source, const BhInput *event) {
    @autoreleasepool {
        if (!bh_mac_web_engine_ready() || event == NULL) {
            return 0u;
        }
        uint64_t view = bh_mac_view_for_source(source);
        return view != 0u ? g_engine.input(view, event) : 0u;
    }
}

void bh_mac_web_close_all(void) {
    for (BhMacSource *source in bh_mac_objects(BhMacSource.class)) {
        if (source->kind == BH_SRC_WEB) {
            bh_source_close(source->handle);
        }
    }
}
