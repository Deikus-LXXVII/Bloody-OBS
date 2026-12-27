#import <WebKit/WebKit.h>
#include <dlfcn.h>
#include <os/lock.h>
#include <string.h>
#import "mac_internal.h"

#define BH_MAC_WEB_SURFACES 4u
#define BH_MAC_OFFSCREEN_ORIGIN (-20000.0)
#define BH_MAC_WEB_MAX_POINTER_BUTTON 4u
#define BH_MAC_WEB_MAX_FPS 240u
#define BH_MAC_WEB_RETRY_NS (NSEC_PER_SEC / 60)
#define BH_MAC_WEB_PAINT_RETRY_SECONDS (1.0 / 60.0)
#define BH_MAC_WEB_PAINT_ANSWER_SECONDS 1.0
#define BH_MAC_WEB_PAINT_FAILURE_LIMIT 12u
#define BH_MAC_WEB_HIDDEN_WORK_LIMIT_NS (10 * (int64_t)NSEC_PER_SEC)
#define BH_MAC_WEB_SCREEN_TIME_SETTLE_NS (2 * (int64_t)NSEC_PER_SEC)

static NSString *const BH_MAC_OBS_SHIM = @""
    "(()=>{if(window.obsstudio)return;"
    "const studio={pluginVersion:'2.24.0',"
    "getControlLevel(callback){if(typeof callback==='function')callback(0);},"
    "onActiveChange:null,onVisibilityChange:null};"
    "Object.defineProperty(window,'obsstudio',{value:studio,enumerable:true});})()";

static NSString *const BH_MAC_OBS_ACTIVITY = @""
    "((active)=>{const studio=window.obsstudio;if(!studio)return;"
    "for(const [callback,event,key] of [[studio.onVisibilityChange,'obsSourceVisibleChanged','visible'],"
    "[studio.onActiveChange,'obsSourceActiveChanged','active']]){"
    "try{if(typeof callback==='function')callback(active);}catch(error){console.error(error);}"
    "window.dispatchEvent(new CustomEvent(event,{detail:{[key]:active}}));}})(%@)";

static NSString *const BH_MAC_INPUT_SCRIPT = @""
    "const root=document.body||document.documentElement;"
    "const pointed=kind<=4;"
    "const target=(pointed?document.elementFromPoint(x,y):document.activeElement)||root;"
    "if(!target)return;"
    "const base={bubbles:true,cancelable:true,composed:true,"
    "shiftKey:(mods&1)!==0,ctrlKey:(mods&2)!==0,altKey:(mods&4)!==0,metaKey:(mods&8)!==0};"
    "if(kind<=3){"
    "const button=kind===1?0:key;"
    "const held=[1,4,2,8,16][key]||0;"
    "const targets=globalThis.pressedTargets=globalThis.pressedTargets||{};"
    "if(kind===2){globalThis.pressedButtons=(globalThis.pressedButtons||0)|held;targets[key]=target;}"
    "if(kind===3){globalThis.pressedButtons=(globalThis.pressedButtons||0)&~held;}"
    "const pointer={...base,clientX:x,clientY:y,button,buttons:globalThis.pressedButtons||0};"
    "const suffix=['move','down','up'][kind-1];"
    "target.dispatchEvent(new PointerEvent('pointer'+suffix,{...pointer,pointerType:'mouse',isPrimary:true}));"
    "const proceed=target.dispatchEvent(new MouseEvent('mouse'+suffix,pointer));"
    "if(kind===2&&proceed){const focusable=target.closest('input,textarea,select,button,a[href],[tabindex],[contenteditable]');"
    "if(focusable)focusable.focus();else if(document.activeElement)document.activeElement.blur();}"
    "if(kind===3){if(targets[key]===target){"
    "target.dispatchEvent(new MouseEvent(key===0?'click':key===2?'contextmenu':'auxclick',pointer));}"
    "delete targets[key];}"
    "return;}"
    "if(kind===4){"
    "if(!target.dispatchEvent(new WheelEvent('wheel',{...base,clientX:x,clientY:y,deltaX:dx,deltaY:dy})))return;"
    "const scroller=(overflow,content,visible)=>{let box=target;"
    "while(box&&!(box[content]>box[visible]&&/(auto|scroll)/.test(getComputedStyle(box)[overflow])))box=box.parentElement;"
    "return box||document.scrollingElement||root;};"
    "if(dx)scroller('overflowX','scrollWidth','clientWidth').scrollBy(dx,0);"
    "if(dy)scroller('overflowY','scrollHeight','clientHeight').scrollBy(0,dy);return;}"
    "const names={8:'Backspace',9:'Tab',13:'Enter',27:'Escape',32:' ',37:'ArrowLeft',38:'ArrowUp',39:'ArrowRight',40:'ArrowDown',46:'Delete'};"
    "const name=text||names[key]||String.fromCharCode(key);"
    "const keyboard={...base,key:name,keyCode:key,which:key};"
    "if(kind===6){target.dispatchEvent(new KeyboardEvent('keyup',keyboard));return;}"
    "if(kind===5){if(!target.dispatchEvent(new KeyboardEvent('keydown',keyboard)))return;"
    "if(name==='Backspace')document.execCommand('delete');"
    "if(name==='Enter'&&target.tagName==='TEXTAREA')document.execCommand('insertLineBreak');return;}"
    "if(!text||!target.dispatchEvent(new KeyboardEvent('keypress',keyboard)))return;"
    "document.execCommand('insertText',false,text);";

static NSString *const BH_MAC_PAINT_SCRIPT = @""
    "return await new Promise(finish=>{const leave=()=>finish(false);addEventListener('pagehide',leave);"
    "requestAnimationFrame(()=>requestAnimationFrame(()=>{removeEventListener('pagehide',leave);finish(true);}));})";

typedef void (^BhMacWebDelivery)(BOOL rendered);

@interface BhMacWebFrameBatch : NSObject {
@public
    NSMutableArray<BhMacWebDelivery> *deliveries;
    BOOL layersFlushed;
}
- (void)flushLayersOnce;
- (void)commit;
@end

@interface BhMacWebView : NSObject <WKNavigationDelegate, WKScriptMessageHandler> {
@public
    uint64_t view;
    uint32_t width;
    uint32_t height;
    BhWebHost host;
    NSWindow *window;
    WKWebView *web;
    WKNavigation *newestNavigation;
    CARenderer *renderer;
    IOSurfaceRef surfaces[BH_MAC_WEB_SURFACES];
    id<MTLTexture> targets[BH_MAC_WEB_SURFACES];
    _Atomic uint32_t busy[BH_MAC_WEB_SURFACES];
    _Atomic int32_t latest;
    _Atomic BOOL closed;
    _Atomic BOOL needsRedraw;
    NSString *css;
    uint64_t paintsWanted;
    uint64_t paintsSettled;
    uint64_t paintAsked;
    uint32_t paintFailures;
    uint64_t paintEndingLoad;
    uint64_t hiddenWorkDeadline;
    uint64_t hiddenWorkQuietSince;
    BOOL active;
    BOOL loading;
    BOOL waking;
    BOOL publishing;
    BOOL crashed;
    BOOL parked;
    BOOL layersStale;
}
- (void)installScripts;
- (void)setActive:(BOOL)wanted;
- (BOOL)awaitsPaint;
- (BOOL)hiddenWorkSpent;
- (void)parkOrPresent;
- (void)showOrHideWeb;
- (void)limitHiddenWork;
- (void)renewHiddenWork;
- (void)abandonWork;
- (void)beginLoading;
- (void)finishLoadingAfterPaint;
- (void)wantPaint;
- (void)askForPaint;
- (void)askForPaintAfter:(NSTimeInterval)delay;
- (void)forgetPaints;
- (void)finishPaint:(uint64_t)paint result:(NSNumber *)result;
- (void)settle;
- (void)finishPublishing:(BOOL)rendered paint:(uint64_t)paint;
- (void)requestRedraw;
- (BOOL)renderAtTime:(uint64_t)targetNs batch:(BhMacWebFrameBatch *)batch;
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

@class BhMacWebBinding;
static NSMutableDictionary<NSNumber *, BhMacWebBinding *> *bh_mac_web_bindings(void);
static id<MTLCommandQueue> g_web_commands;

static id<MTLCommandQueue> bh_mac_web_commands(void) {
    @synchronized(bh_mac_web_bindings()) {
        if (g_web_commands == nil) {
            g_web_commands = [bh_mac_device() newCommandQueue];
        }
        return g_web_commands;
    }
}

@implementation BhMacWebFrameBatch
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        deliveries = [NSMutableArray array];
    }
    return self;
}

- (void)flushLayersOnce {
    if (!layersFlushed) {
        layersFlushed = YES;
        [CATransaction flush];
    }
}

- (void)commit {
    if (deliveries.count == 0u) {
        return;
    }
    NSArray<BhMacWebDelivery> *finished = [deliveries copy];
    [deliveries removeAllObjects];
    id<MTLCommandBuffer> after = [bh_mac_web_commands() commandBuffer];
    if (after == nil) {
        for (BhMacWebDelivery deliver in finished) {
            deliver(NO);
        }
        return;
    }
    [after addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        BOOL rendered = completed.status == MTLCommandBufferStatusCompleted;
        for (BhMacWebDelivery deliver in finished) {
            deliver(rendered);
        }
    }];
    [after commit];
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

static void bh_mac_web_release_after_screen_time_settles(WKWebView *detached) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, BH_MAC_WEB_SCREEN_TIME_SETTLE_NS), dispatch_get_main_queue(), ^{
        (void)detached;
    });
}

@implementation BhMacWebView
- (void)installScripts {
    WKUserContentController *controller = web.configuration.userContentController;
    [controller removeAllUserScripts];
    [controller addUserScript:[[WKUserScript alloc] initWithSource:BH_MAC_OBS_SHIM
                                                     injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                  forMainFrameOnly:NO]];
    if (css.length > 0) {
        [controller addUserScript:[[WKUserScript alloc] initWithSource:bh_mac_css_script(css)
                                                         injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                      forMainFrameOnly:YES]];
    }
}

- (void)requestRedraw {
    atomic_store_explicit(&needsRedraw, YES, memory_order_release);
}

- (void)setActive:(BOOL)wanted {
    if (wanted && !active) {
        paintFailures = 0u;
    }
    active = wanted;
    [self parkOrPresent];
}

- (BOOL)awaitsPaint {
    return paintsWanted != paintsSettled && ![self hiddenWorkSpent];
}

- (void)parkOrPresent {
    BOOL idle = !active && !loading && !waking && ![self awaitsPaint];
    if (idle != parked) {
        parked = idle;
        [self showOrHideWeb];
    }
    [self limitHiddenWork];
}

- (void)showOrHideWeb {
    if (parked) {
        [self forgetPaints];
        layersStale = YES;
        if ([self hiddenWorkSpent]) {
            hiddenWorkQuietSince = bh_now_ns();
        }
        web.hidden = YES;
    } else {
        waking = !crashed;
        web.hidden = NO;
        [self wantPaint];
    }
}

- (BOOL)hiddenWorkSpent {
    return hiddenWorkDeadline != 0u && bh_now_ns() >= hiddenWorkDeadline;
}

- (void)limitHiddenWork {
    if (active) {
        hiddenWorkDeadline = 0u;
    }
    if (active || parked || hiddenWorkDeadline != 0u) {
        return;
    }
    uint64_t deadline = bh_now_ns() + BH_MAC_WEB_HIDDEN_WORK_LIMIT_NS;
    hiddenWorkDeadline = deadline;
    __weak BhMacWebView *pending = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, BH_MAC_WEB_HIDDEN_WORK_LIMIT_NS), dispatch_get_main_queue(), ^{
        BhMacWebView *late = pending;
        if (late != nil && !late->parked && late->hiddenWorkDeadline == deadline) {
            [late abandonWork];
        }
    });
}

- (void)renewHiddenWork {
    hiddenWorkDeadline = 0u;
    paintFailures = 0u;
    [self limitHiddenWork];
}

- (void)abandonWork {
    loading = NO;
    waking = NO;
    [self forgetPaints];
    [self settle];
}

- (void)wantPaint {
    if (parked || crashed || renderer == nil) {
        return;
    }
    BOOL idle = paintsWanted == paintsSettled;
    BOOL answerCurrent = paintAsked == paintsWanted;
    paintsWanted += 1u;
    if (idle) {
        [self askForPaint];
    } else if (answerCurrent) {
        [self askForPaintAfter:BH_MAC_WEB_PAINT_ANSWER_SECONDS];
    }
}

- (void)askForPaintAfter:(NSTimeInterval)delay {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(askForPaint) object:nil];
    [self performSelector:@selector(askForPaint) withObject:nil afterDelay:delay inModes:@[NSRunLoopCommonModes]];
}

- (void)forgetPaints {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(askForPaint) object:nil];
    paintsSettled = paintsWanted;
    paintAsked = 0u;
    paintEndingLoad = 0u;
    paintFailures = 0u;
}

- (void)askForPaint {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(askForPaint) object:nil];
    uint64_t paint = paintsWanted;
    paintAsked = paint;
    __weak BhMacWebView *pending = self;
    [web callAsyncJavaScript:BH_MAC_PAINT_SCRIPT
                   arguments:nil
                     inFrame:nil
              inContentWorld:WKContentWorld.defaultClientWorld
           completionHandler:^(id result, NSError *error) {
        [pending finishPaint:paint result:error == nil ? result : nil];
    }];
}

- (void)finishPaint:(uint64_t)paint result:(NSNumber *)result {
    if (paint != paintAsked) {
        return;
    }
    paintAsked = 0u;
    BOOL drawn = result.boolValue;
    paintFailures = drawn ? 0u : paintFailures + 1u;
    BOOL failing = paintFailures >= BH_MAC_WEB_PAINT_FAILURE_LIMIT;
    BOOL presentable = drawn || (active && (!layersStale || failing));
    BOOL changed = result != nil || layersStale || renderer.layer == nil;
    layersStale = !presentable;
    if (presentable && changed) {
        if (renderer.layer == nil) {
            renderer.layer = web.layer;
        }
        [self requestRedraw];
    }
    if (!drawn) {
        [self askForPaintAfter:result == nil && failing ? BH_MAC_WEB_PAINT_ANSWER_SECONDS : BH_MAC_WEB_PAINT_RETRY_SECONDS];
        return;
    }
    paintsSettled = paint;
    waking = NO;
    if (paintEndingLoad != 0u && paint >= paintEndingLoad) {
        paintEndingLoad = 0u;
        loading = NO;
    }
    if (paintsWanted > paint) {
        [self askForPaint];
    }
    [self settle];
}

- (void)settle {
    if (active || loading || waking || parked || layersStale || [self awaitsPaint]) {
        [self parkOrPresent];
        return;
    }
    if (publishing) {
        return;
    }
    publishing = YES;
    __weak BhMacWebView *pending = self;
    uint64_t paint = paintsWanted;
    BhMacWebDelivery finish = ^(BOOL rendered) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, rendered ? 0 : BH_MAC_WEB_RETRY_NS), dispatch_get_main_queue(), ^{
            [pending finishPublishing:rendered paint:paint];
        });
    };
    BhMacWebFrameBatch *batch = [[BhMacWebFrameBatch alloc] init];
    [self requestRedraw];
    if ([self renderAtTime:bh_now_ns() batch:batch]) {
        [batch->deliveries addObject:finish];
        [batch commit];
    } else {
        finish(NO);
    }
}

- (void)finishPublishing:(BOOL)rendered paint:(uint64_t)paint {
    publishing = NO;
    if (rendered ? paint == paintsWanted : [self hiddenWorkSpent]) {
        [self parkOrPresent];
    } else {
        [self settle];
    }
}

- (void)beginLoading {
    uint64_t now = bh_now_ns();
    if (parked && now - hiddenWorkQuietSince >= BH_MAC_WEB_HIDDEN_WORK_LIMIT_NS) {
        hiddenWorkDeadline = 0u;
    }
    hiddenWorkQuietSince = now;
    crashed = NO;
    loading = ![self hiddenWorkSpent];
    paintEndingLoad = 0u;
    [self parkOrPresent];
}

- (void)finishLoadingAfterPaint {
    [self wantPaint];
    paintEndingLoad = loading ? paintsWanted : 0u;
}

- (void)failNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (navigation != nil && newestNavigation != nil && navigation != newestNavigation) {
        return;
    }
    [self finishLoadingAfterPaint];
    bh_mac_web_emit(self, BH_WEB_STATE_FAILED, error.localizedDescription);
}

- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {
    newestNavigation = navigation;
    [self beginLoading];
    bh_mac_web_emit(self, BH_WEB_STATE_LOADING, @"");
}

- (void)webView:(WKWebView *)webView didCommitNavigation:(WKNavigation *)navigation {
    layersStale = layersStale || !active;
    [self wantPaint];
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    bh_mac_web_emit(self, BH_WEB_STATE_MESSAGE, [message.body description]);
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    [self finishLoadingAfterPaint];
    bh_mac_web_emit(self, BH_WEB_STATE_READY, @"");
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self failNavigation:navigation withError:error];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self failNavigation:navigation withError:error];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    layersStale = YES;
    crashed = YES;
    [self abandonWork];
    bh_mac_web_emit(self, BH_WEB_STATE_CRASHED, @"");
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

- (BOOL)renderAtTime:(uint64_t)targetNs batch:(BhMacWebFrameBatch *)batch {
    int32_t slot = [self freeSurface];
    if (layersStale || renderer.layer == nil) {
        return YES;
    }
    if (slot < 0) {
        return NO;
    }
    [batch flushLayersOnce];
    [renderer beginFrameAtTime:CACurrentMediaTime() timeStamp:NULL];
    BOOL forced = atomic_exchange_explicit(&needsRedraw, NO, memory_order_acq_rel);
    if (!forced && CGRectIsEmpty(renderer.updateBounds)) {
        [renderer endFrame];
        return YES;
    }
    id<MTLCommandBuffer> before = [bh_mac_web_commands() commandBuffer];
    if (before == nil) {
        [renderer endFrame];
        [self requestRedraw];
        return NO;
    }
    atomic_store_explicit(&busy[slot], 1u, memory_order_release);

    MTLRenderPassDescriptor *clear = [MTLRenderPassDescriptor renderPassDescriptor];
    clear.colorAttachments[0].texture = targets[slot];
    clear.colorAttachments[0].loadAction = MTLLoadActionClear;
    clear.colorAttachments[0].storeAction = MTLStoreActionStore;
    clear.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    [[before renderCommandEncoderWithDescriptor:clear] endEncoding];
    [before commit];

    [renderer setDestination:targets[slot]];
    [renderer addUpdateRect:renderer.bounds];
    [renderer render];
    [renderer endFrame];

    BhMacWebView *owner = self;
    [batch->deliveries addObject:^(BOOL rendered) {
        if (!atomic_load_explicit(&owner->closed, memory_order_acquire) && rendered && owner->host.frame != NULL) {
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
        } else {
            [owner requestRedraw];
        }
        atomic_store_explicit(&owner->busy[slot], 0u, memory_order_release);
    }];
    return YES;
}

- (void)close {
    atomic_store_explicit(&closed, YES, memory_order_release);
    [self forgetPaints];
    renderer.layer = nil;
    renderer = nil;
    web.navigationDelegate = nil;
    [web.configuration.userContentController removeScriptMessageHandlerForName:@"bloody"];
    [web stopLoading];
    [window orderOut:nil];
    window.contentView = nil;
    [web.configuration.userContentController removeAllUserScripts];
    if (newestNavigation != nil && !crashed) {
        [web loadHTMLString:@"" baseURL:nil];
    }
    bh_mac_web_release_after_screen_time_settles(web);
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
static BhMacWebFrameBatch *g_tick_batch;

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

static void bh_mac_web_keep_running_while_hidden(WKPreferences *preferences) {
    preferences.inactiveSchedulingPolicy = WKInactiveSchedulingPolicyNone;
    SEL throttling = NSSelectorFromString(@"_setHiddenPageDOMTimerThrottlingEnabled:");
    if ([preferences respondsToSelector:throttling]) {
        ((void (*)(id, SEL, BOOL))[preferences methodForSelector:throttling])(preferences, throttling, NO);
    }
}

static BOOL bh_mac_web_load(BhMacWebView *view, const uint8_t *url, size_t url_len) {
    NSString *text = [[NSString alloc] initWithBytes:url length:url_len encoding:NSUTF8StringEncoding];
    NSURL *address = text.length > 0 ? [NSURL URLWithString:text] : nil;
    if (address == nil) {
        return NO;
    }
    [view renewHiddenWork];
    [view beginLoading];
    if (address.isFileURL) {
        view->newestNavigation = [view->web loadFileURL:address allowingReadAccessToURL:address.URLByDeletingLastPathComponent];
    } else {
        view->newestNavigation = [view->web loadRequest:[NSURLRequest requestWithURL:address]];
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
            view->active = YES;
            atomic_store_explicit(&view->latest, -1, memory_order_relaxed);
            if (!bh_mac_web_allocate_surfaces(view)) {
                return;
            }
            NSRect frame = NSMakeRect(0, 0, desc->w, desc->h);
            WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
            configuration.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
            bh_mac_web_keep_running_while_hidden(configuration.preferences);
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
            [view installScripts];
            bh_mac_web_keep_rendering_offscreen(view);
            [view->window orderFrontRegardless];

            id<MTLCommandQueue> commands = bh_mac_web_commands();
            if (commands == nil) {
                [view close];
                return;
            }
            view->renderer = [CARenderer rendererWithMTLTexture:view->targets[0]
                                                        options:@{kCARendererMetalCommandQueue: commands}];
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
        view->host.event(view->host.ctx, view->view, BH_EV_WEB_STATE, BH_WEB_STATE_ALPHA,
                         (const uint8_t *)counts, sizeof(counts));
    }
}

static void (^bh_mac_redraw_after_script(BhMacWebView *view))(id, NSError *) {
    [view requestRedraw];
    __weak BhMacWebView *scripted = view;
    return ^(id result, NSError *error) {
        (void)result;
        (void)error;
        [scripted requestRedraw];
    };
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
                case BH_WEB_CMD_NAVIGATE:
                    accepted = bh_mac_web_load(view, arg, len) ? 1u : 0u;
                    break;
                case BH_WEB_CMD_RELOAD:
                    [view renewHiddenWork];
                    view->newestNavigation = [view->web reload];
                    [view requestRedraw];
                    break;
                case BH_WEB_CMD_SET_CSS:
                    view->css = text;
                    [view installScripts];
                    [view->web evaluateJavaScript:bh_mac_css_script(text ?: @"") completionHandler:bh_mac_redraw_after_script(view)];
                    break;
                case BH_WEB_CMD_EVAL_JS:
                    [view->web evaluateJavaScript:text ?: @"" completionHandler:bh_mac_redraw_after_script(view)];
                    break;
                case BH_WEB_CMD_SET_MUTED:
                    accepted = len == 1u && arg[0] <= 1u ? 1u : 0u;
                    if (accepted != 0u) {
                        [view->web setAllMediaPlaybackSuspended:arg[0] == 1u completionHandler:nil];
                    }
                    break;
                case BH_WEB_CMD_PROBE_ALPHA:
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
    if (event == NULL || event->kind < BH_WEB_INPUT_MOVE || event->kind > BH_WEB_INPUT_CHAR) {
        return 0u;
    }
    BhInput input = *event;
    if ((input.kind == BH_WEB_INPUT_DOWN || input.kind == BH_WEB_INPUT_UP) && input.key > BH_MAC_WEB_MAX_POINTER_BUTTON) {
        return 0u;
    }
    if (input.kind >= BH_WEB_INPUT_KEY_DOWN && input.key == 0u && input.text_utf32 == 0u) {
        return 0u;
    }
    __block uint32_t accepted = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            BhMacWebView *view = g_views[@(view_id)];
            if (view == nil) {
                return;
            }
            uint32_t scalar = input.text_utf32;
            NSString *text = scalar != 0u
                ? [[NSString alloc] initWithBytes:&scalar length:sizeof(scalar) encoding:NSUTF32LittleEndianStringEncoding]
                : @"";
            if (text == nil) {
                return;
            }
            [view->web callAsyncJavaScript:BH_MAC_INPUT_SCRIPT
                                 arguments:@{
                                     @"kind": @(input.kind), @"mods": @(input.mods), @"x": @(input.x), @"y": @(input.y),
                                     @"dx": @(input.dx), @"dy": @(input.dy), @"key": @(input.key), @"text": text
                                 }
                                   inFrame:nil
                            inContentWorld:WKContentWorld.defaultClientWorld
                         completionHandler:bh_mac_redraw_after_script(view)];
            accepted = 1u;
        }
    });
    return accepted;
}

static uint32_t bh_mac_engine_tick(uint64_t view_id, uint64_t target_ns) {
    __block uint32_t rendered = 0u;
    bh_mac_on_main(^{
        @autoreleasepool {
            BhMacWebView *view = g_views[@(view_id)];
            if (view != nil) {
                BhMacWebFrameBatch *batch = g_tick_batch ?: [[BhMacWebFrameBatch alloc] init];
                [view renderAtTime:target_ns batch:batch];
                if (batch != g_tick_batch) {
                    [batch commit];
                }
                rendered = 1u;
            }
        }
    });
    return rendered;
}

static void bh_mac_engine_set_active(uint64_t view_id, BOOL active) {
    bh_mac_on_main(^{
        @autoreleasepool {
            [g_views[@(view_id)] setActive:active];
        }
    });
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

#define BH_MAC_WEB_ENGINE_SLOTS 4u

typedef uint32_t (*BhMacWebEngineEntry)(const BhWebHost *host, BhWebEngine *out);

typedef struct BhMacWebBridge {
    uint32_t engine;
    const char *library;
    const char *loadError;
    const char *contractError;
} BhMacWebBridge;

static const BhMacWebBridge BH_MAC_WEB_BRIDGES[] = {
    {BH_ENGINE_SERVO, "libbloody_servo_bridge.dylib", "cannot load the servo_bridge library",
     "servo_bridge does not implement the web engine ABI"},
    {BH_ENGINE_CHROME, "libbloody_chrome_bridge.dylib", "cannot load the chrome_bridge library",
     "chrome_bridge does not implement the web engine ABI"}
};
#define BH_MAC_WEB_BRIDGE_COUNT (sizeof(BH_MAC_WEB_BRIDGES) / sizeof(BH_MAC_WEB_BRIDGES[0]))

@interface BhMacWebBinding : NSObject {
@public
    BhWebEngine api;
    uint32_t engine;
    uint64_t view;
    uint64_t source;
    uint64_t audioPort;
    uint64_t refreshIntervalNs;
    uint64_t nextTickNs;
    BOOL closing;
}
@end

@implementation BhMacWebBinding
@end

static os_unfair_lock g_engines_lock = OS_UNFAIR_LOCK_INIT;
static pthread_mutex_t g_engine_load_lock = PTHREAD_MUTEX_INITIALIZER;
static BhWebEngine g_engines[BH_MAC_WEB_ENGINE_SLOTS];
static BhWebHost g_hosts[BH_MAC_WEB_ENGINE_SLOTS];
static NSMutableDictionary<NSNumber *, BhMacWebBinding *> *g_bindings;
static NSMutableIndexSet *g_retired_views[BH_MAC_WEB_ENGINE_SLOTS];
static BOOL g_web_opening;
static dispatch_source_t g_refresh_timer;
static uint64_t g_refresh_interval_ns;
static NSMutableArray<BhMacWebBinding *> *g_refreshing;

static BhWebEngine bh_mac_web_engine(uint32_t engine) {
    BhWebEngine found = {0};
    if (engine < BH_MAC_WEB_ENGINE_SLOTS) {
        os_unfair_lock_lock(&g_engines_lock);
        found = g_engines[engine];
        os_unfair_lock_unlock(&g_engines_lock);
    }
    return found;
}

static void bh_mac_web_set_engine(uint32_t engine, BhWebEngine value) {
    os_unfair_lock_lock(&g_engines_lock);
    g_engines[engine] = value;
    os_unfair_lock_unlock(&g_engines_lock);
}

static NSMutableDictionary<NSNumber *, BhMacWebBinding *> *bh_mac_web_bindings(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_bindings = [NSMutableDictionary dictionary];
    });
    return g_bindings;
}

static BhMacWebBinding *bh_mac_web_binding_for_view_locked(uint32_t engine, uint64_t view) {
    if (view < NSNotFound && [g_retired_views[engine] containsIndex:view]) {
        return nil;
    }
    BhMacWebBinding *opening = nil;
    for (BhMacWebBinding *binding in g_bindings.objectEnumerator) {
        if (binding->engine != engine) {
            continue;
        }
        if (binding->view == view) {
            return binding->closing ? nil : binding;
        }
        if (binding->view == 0u && !binding->closing) {
            opening = binding;
        }
    }
    return opening;
}

static uint64_t bh_mac_web_source_for_view(uint32_t engine, uint64_t view) {
    @synchronized(bh_mac_web_bindings()) {
        BhMacWebBinding *binding = bh_mac_web_binding_for_view_locked(engine, view);
        return binding != nil ? binding->source : 0u;
    }
}

static void bh_mac_web_frame(void *context, uint64_t view, const BhSurface *surface, uint64_t pts_ns) {
    if (surface == NULL || surface->kind != BH_SURFACE_IOSURFACE) {
        return;
    }
    @autoreleasepool {
        uint64_t handle = bh_mac_web_source_for_view((uint32_t)(uintptr_t)context, view);
        BhMacSource *source = handle != 0u ? bh_mac_source_find(handle) : nil;
        IOSurfaceRef shared = source != nil ? IOSurfaceLookup((IOSurfaceID)surface->handle) : NULL;
        if (shared == NULL) {
            return;
        }
        CVPixelBufferRef buffer = NULL;
        if (CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, shared, NULL, &buffer) == kCVReturnSuccess) {
            [source publishPixelBuffer:buffer ptsNs:pts_ns flags:surface->flags & ~BH_MAC_FRAME_OPAQUE];
            CVPixelBufferRelease(buffer);
        }
        CFRelease(shared);
    }
}

static void bh_mac_web_audio(void *context, uint64_t view, const float *pcm, size_t frames, uint32_t channels, uint32_t rate,
                             uint64_t pts_ns) {
    @autoreleasepool {
        @synchronized(bh_mac_web_bindings()) {
            BhMacWebBinding *binding = bh_mac_web_binding_for_view_locked((uint32_t)(uintptr_t)context, view);
            if (binding == nil) {
                return;
            }
            if (binding->audioPort == 0u) {
                binding->audioPort = bh_mac_audio_open_passive(rate, channels);
                if (binding->audioPort != 0u) {
                    bh_mac_push_event(BH_EV_WEB_AUDIO_PORT, 0u, binding->source, binding->audioPort, 0u);
                }
            }
            bh_mac_audio_feed_passive(binding->audioPort, pcm, frames, channels, pts_ns);
        }
    }
}

static void bh_mac_web_event(void *context, uint64_t view, uint32_t kind, uint32_t code, const uint8_t *text, size_t len) {
    @autoreleasepool {
        uint64_t source = bh_mac_web_source_for_view((uint32_t)(uintptr_t)context, view);
        if (source == 0u) {
            return;
        }
        uint64_t payload[2] = {len, 0u};
        if (code == BH_WEB_STATE_ALPHA && text != NULL && len == sizeof(payload)) {
            memcpy(payload, text, sizeof(payload));
        }
        bh_mac_push_event(kind, code, source, payload[0], payload[1]);
    }
}

static const BhWebHost *bh_mac_web_host(uint32_t engine) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (uint32_t slot = 0; slot < BH_MAC_WEB_ENGINE_SLOTS; ++slot) {
            g_hosts[slot] = (BhWebHost){
                .abi = BH_ABI_VERSION,
                .ctx = (void *)(uintptr_t)slot,
                .frame = bh_mac_web_frame,
                .audio = bh_mac_web_audio,
                .event = bh_mac_web_event,
                .now_ns = bh_now_ns
            };
        }
    });
    return &g_hosts[engine];
}

static bool bh_mac_web_engine_ready(void) {
    static dispatch_once_t once;
    static bool ready = false;
    dispatch_once(&once, ^{
        BhWebEngine engine = {0};
        ready = bh_web_engine_entry(bh_mac_web_host(BH_ENGINE_WEBKIT), &engine) != 0u;
        bh_mac_web_set_engine(BH_ENGINE_WEBKIT, engine);
    });
    return ready;
}

static NSString *bh_mac_web_library_path(const BhMacWebBridge *bridge, const uint8_t *path, size_t len) {
    if (path == NULL && len > 0u) {
        return nil;
    }
    bool supplied = len > 0u;
    if (supplied && memchr(path, '\0', len) != NULL) {
        return nil;
    }
    NSString *requested = supplied ? [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding]
                                   : @(bridge->library);
    if (bh_mac_holds_nul(requested)) {
        return nil;
    }
    if (requested == nil || [requested containsString:@"/"]) {
        return requested;
    }
    return [NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:requested];
}

static uint32_t bh_mac_web_load_bridge_locked(const BhMacWebBridge *bridge, const uint8_t *path, size_t len) {
    if (bh_mac_web_engine(bridge->engine).open != NULL) {
        return 1u;
    }
    NSString *resolved = bh_mac_web_library_path(bridge, path, len);
    void *library = resolved.length > 0u ? dlopen(resolved.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL) : NULL;
    if (library == NULL) {
        bh_common_set_error(bridge->loadError);
        return 0u;
    }
    BhMacWebEngineEntry entry = (BhMacWebEngineEntry)dlsym(library, "bh_web_engine_entry");
    BhWebEngine engine = {0};
    if (entry == NULL || entry(bh_mac_web_host(bridge->engine), &engine) == 0u || engine.abi != BH_ABI_VERSION
        || engine.engine != bridge->engine || engine.open == NULL || engine.tick == NULL || engine.close == NULL) {
        dlclose(library);
        bh_common_set_error(bridge->contractError);
        return 0u;
    }
    bh_mac_web_set_engine(bridge->engine, engine);
    return 1u;
}

uint32_t bh_web_engine_load(uint32_t engine, const uint8_t *library_path, size_t len) {
    @autoreleasepool {
        if (engine == BH_ENGINE_WEBKIT) {
            return bh_mac_web_engine_ready() ? 1u : 0u;
        }
        for (size_t index = 0; index < BH_MAC_WEB_BRIDGE_COUNT; ++index) {
            if (BH_MAC_WEB_BRIDGES[index].engine == engine) {
                pthread_mutex_lock(&g_engine_load_lock);
                uint32_t loaded = bh_mac_web_load_bridge_locked(&BH_MAC_WEB_BRIDGES[index], library_path, len);
                pthread_mutex_unlock(&g_engine_load_lock);
                return loaded;
            }
        }
        bh_common_set_error("web engine is not available on the macOS host");
        return 0u;
    }
}

uint64_t bh_mac_web_engines_mask(void) {
    uint64_t mask = 1ull << BH_ENGINE_WEBKIT;
    for (size_t index = 0; index < BH_MAC_WEB_BRIDGE_COUNT; ++index) {
        uint32_t engine = BH_MAC_WEB_BRIDGES[index].engine;
        mask |= bh_mac_web_engine(engine).open != NULL ? 1ull << engine : 0u;
    }
    return mask;
}

static void bh_mac_web_refresh_due_views(void) {
    @autoreleasepool {
        uint64_t now = bh_now_ns();
        BhMacWebFrameBatch *batch = [[BhMacWebFrameBatch alloc] init];
        g_tick_batch = batch;
        for (BhMacWebBinding *binding in [g_refreshing copy]) {
            if (![g_refreshing containsObject:binding]) {
                continue;
            }
            if (binding->nextTickNs == 0u) {
                binding->nextTickNs = now;
            }
            if (now + g_refresh_interval_ns / 2u < binding->nextTickNs) {
                continue;
            }
            uint64_t late = now > binding->nextTickNs ? now - binding->nextTickNs : 0u;
            binding->nextTickNs += (late / binding->refreshIntervalNs + 1u) * binding->refreshIntervalNs;
            binding->api.tick(binding->view, now);
        }
        g_tick_batch = nil;
        [batch commit];
    }
}

static uint64_t bh_mac_web_next_delay_ns(uint64_t now, uint64_t interval) {
    uint64_t delay = interval;
    for (BhMacWebBinding *binding in g_refreshing) {
        if (binding->nextTickNs == 0u || binding->nextTickNs <= now) {
            return 0u;
        }
        uint64_t remaining = binding->nextTickNs - now;
        if (remaining < delay) {
            delay = remaining;
        }
    }
    return delay;
}

static void bh_mac_web_reschedule_refresh(void) {
    uint64_t interval = 0u;
    for (BhMacWebBinding *binding in g_refreshing) {
        interval = interval == 0u ? binding->refreshIntervalNs : MIN(interval, binding->refreshIntervalNs);
    }
    if (interval == g_refresh_interval_ns) {
        return;
    }
    g_refresh_interval_ns = interval;
    if (interval == 0u) {
        if (g_refresh_timer != nil) {
            dispatch_source_cancel(g_refresh_timer);
            g_refresh_timer = nil;
        }
        return;
    }
    BOOL created = g_refresh_timer == nil;
    if (created) {
        g_refresh_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        if (g_refresh_timer == nil) {
            g_refresh_interval_ns = 0u;
            return;
        }
        dispatch_source_set_event_handler(g_refresh_timer, ^{
            bh_mac_web_refresh_due_views();
        });
    }
    uint64_t delay = bh_mac_web_next_delay_ns(bh_now_ns(), interval);
    dispatch_source_set_timer(g_refresh_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay), interval, NSEC_PER_MSEC);
    if (created) {
        dispatch_resume(g_refresh_timer);
    }
}

static void bh_mac_web_start_refresh(BhMacWebBinding *binding) {
    if (g_refreshing == nil) {
        g_refreshing = [NSMutableArray array];
    }
    if ([g_refreshing containsObject:binding]) {
        return;
    }
    binding->nextTickNs = bh_now_ns() + binding->refreshIntervalNs;
    [g_refreshing addObject:binding];
    bh_mac_web_reschedule_refresh();
}

static void bh_mac_web_stop_refresh(BhMacWebBinding *binding) {
    [g_refreshing removeObjectIdenticalTo:binding];
    bh_mac_web_reschedule_refresh();
}

static void bh_mac_web_retire_view_locked(uint32_t engine, uint64_t view) {
    if (view == 0u || view >= NSNotFound) {
        return;
    }
    if (g_retired_views[engine] == nil) {
        g_retired_views[engine] = [NSMutableIndexSet indexSet];
    }
    [g_retired_views[engine] addIndex:view];
}

static void bh_mac_web_release_binding(BhMacWebBinding *binding) {
    @synchronized(bh_mac_web_bindings()) {
        binding->closing = YES;
    }
    if (binding->view != 0u) {
        binding->api.close(binding->view);
    }
    @synchronized(bh_mac_web_bindings()) {
        bh_mac_web_retire_view_locked(binding->engine, binding->view);
        [g_bindings removeObjectForKey:@(binding->source)];
    }
    if (binding->audioPort != 0u) {
        bh_audio_close(binding->audioPort);
    }
}

static uint64_t bh_mac_web_open_view(BhMacWebBinding *binding, const BhWebDesc *desc, const uint8_t *url, size_t url_len) {
    @synchronized(bh_mac_web_bindings()) {
        g_bindings[@(binding->source)] = binding;
    }
    g_web_opening = YES;
    uint64_t view = binding->api.open(desc, url, url_len);
    g_web_opening = NO;
    @synchronized(bh_mac_web_bindings()) {
        binding->view = view;
        if (view < NSNotFound) {
            [g_retired_views[binding->engine] removeIndex:view];
        }
    }
    return view;
}

static void bh_mac_web_announce_activity(const BhWebEngine *api, uint64_t view, BOOL active) {
    NSData *script = [[NSString stringWithFormat:BH_MAC_OBS_ACTIVITY, active ? @"true" : @"false"]
        dataUsingEncoding:NSUTF8StringEncoding];
    api->command(view, BH_WEB_CMD_EVAL_JS, script.bytes, script.length);
}

static void bh_mac_after_visibility_update(dispatch_block_t block) {
    CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(
        kCFAllocatorDefault, kCFRunLoopBeforeWaiting | kCFRunLoopExit, false, LONG_MAX,
        ^(CFRunLoopObserverRef fired, CFRunLoopActivity activity) {
            (void)fired;
            (void)activity;
            block();
        });
    if (observer != NULL) {
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
        CFRelease(observer);
    }
}

static uint64_t bh_mac_web_open_on_main(const BhWebDesc *desc, uint32_t engine, const uint8_t *url, size_t url_len) {
    if (g_web_opening) {
        bh_common_set_error("another web source is still opening");
        return 0u;
    }
    BhWebEngine api = bh_mac_web_engine(engine);
    BhMacSource *source = api.open != NULL ? bh_mac_source_create(BH_SRC_WEB) : nil;
    if (source == nil) {
        return 0u;
    }
    BhMacWebBinding *binding = [[BhMacWebBinding alloc] init];
    binding->api = api;
    binding->engine = engine;
    binding->source = source->handle;
    uint64_t view = bh_mac_web_open_view(binding, desc, url, url_len);
    if (view == 0u) {
        bh_mac_web_release_binding(binding);
        bh_source_close(source->handle);
        bh_common_set_error("the web engine could not open the web source");
        return 0u;
    }
    uint32_t fps = desc->fps != 0u ? desc->fps : 60u;
    binding->refreshIntervalNs = BH_MAC_NS_PER_SECOND / MIN(fps, BH_MAC_WEB_MAX_FPS);
    __block BOOL running = YES;
    __block BOOL announced = YES;
    bh_mac_activity_retain();
    bool installed = bh_mac_source_install(source, ^(BOOL active) {
        bh_mac_on_main(^{
            if (binding->closing || active == running) {
                return;
            }
            running = active;
            if (engine == BH_ENGINE_WEBKIT) {
                if (active) {
                    bh_mac_engine_set_active(view, YES);
                    bh_mac_after_visibility_update(^{
                        if (running && !announced && !binding->closing) {
                            announced = YES;
                            bh_mac_web_announce_activity(&api, view, YES);
                        }
                    });
                } else {
                    if (announced) {
                        announced = NO;
                        bh_mac_web_announce_activity(&api, view, NO);
                    }
                    bh_mac_engine_set_active(view, NO);
                }
            }
            if (active) {
                bh_mac_web_start_refresh(binding);
            } else {
                bh_mac_web_stop_refresh(binding);
            }
        });
    }, ^{
        bh_mac_on_main(^{
            bh_mac_web_stop_refresh(binding);
            bh_mac_web_release_binding(binding);
            bh_mac_activity_release();
        });
    }, nil);
    if (installed && running && !binding->closing) {
        bh_mac_web_start_refresh(binding);
    }
    return installed ? source->handle : 0u;
}

uint64_t bh_web_open(const BhWebDesc *desc, const uint8_t *url, size_t url_len) {
    @autoreleasepool {
        uint32_t engine = desc != NULL && desc->engine != 0u ? desc->engine : BH_ENGINE_WEBKIT;
        if (desc == NULL || url == NULL || !bh_mac_web_engine_ready() || bh_mac_web_engine(engine).open == NULL) {
            bh_common_set_error("web source needs a URL and a loaded web engine");
            return 0u;
        }
        __block uint64_t handle = 0u;
        bh_mac_on_main(^{
            @autoreleasepool {
                handle = bh_mac_web_open_on_main(desc, engine, url, url_len);
            }
        });
        return handle;
    }
}

static bool bh_mac_web_view_for_source(uint64_t source, uint32_t *engine_out, uint64_t *view_out) {
    @synchronized(bh_mac_web_bindings()) {
        BhMacWebBinding *binding = g_bindings[@(source)];
        if (binding == nil || binding->closing || binding->view == 0u) {
            return false;
        }
        *engine_out = binding->engine;
        *view_out = binding->view;
        return true;
    }
}

uint32_t bh_web_command(uint64_t source, uint32_t op, const uint8_t *arg, size_t len) {
    @autoreleasepool {
        uint32_t engine = 0u;
        uint64_t view = 0u;
        if (!bh_mac_web_view_for_source(source, &engine, &view)) {
            return 0u;
        }
        BhWebEngine api = bh_mac_web_engine(engine);
        return api.command != NULL ? api.command(view, op, arg, len) : 0u;
    }
}

uint32_t bh_web_input(uint64_t source, const BhInput *event) {
    @autoreleasepool {
        uint32_t engine = 0u;
        uint64_t view = 0u;
        if (event == NULL || !bh_mac_web_view_for_source(source, &engine, &view)) {
            return 0u;
        }
        BhWebEngine api = bh_mac_web_engine(engine);
        return api.input != NULL ? api.input(view, event) : 0u;
    }
}

void bh_mac_web_close_all(void) {
    for (BhMacSource *source in bh_mac_objects(BhMacSource.class)) {
        if (source->kind == BH_SRC_WEB) {
            bh_source_close(source->handle);
        }
    }
    for (size_t index = 0; index < BH_MAC_WEB_BRIDGE_COUNT; ++index) {
        uint32_t engine = BH_MAC_WEB_BRIDGES[index].engine;
        BhWebEngine api = bh_mac_web_engine(engine);
        if (api.open == NULL) {
            continue;
        }
        bh_mac_web_set_engine(engine, (BhWebEngine){0});
        bh_mac_on_main(^{
            if (api.shutdown != NULL) {
                api.shutdown();
            }
            @synchronized(bh_mac_web_bindings()) {
                g_retired_views[engine] = nil;
            }
        });
    }
    bool used = false;
    @synchronized(bh_mac_web_bindings()) {
        used = g_retired_views[BH_ENGINE_WEBKIT] != nil || g_web_commands != nil;
    }
    if (used) {
        bh_mac_on_main(^{
            @synchronized(bh_mac_web_bindings()) {
                g_retired_views[BH_ENGINE_WEBKIT] = nil;
                g_web_commands = nil;
            }
        });
    }
}
