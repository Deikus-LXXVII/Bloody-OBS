#import <WebKit/WebKit.h>
#include <arpa/inet.h>
#include <objc/runtime.h>
#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>
#import "mac_internal.h"

#define HARNESS_WIDTH 320u
#define HARNESS_HEIGHT 180u
#define HARNESS_REST_SECONDS 20.0
#define HARNESS_LIMIT_SECONDS 14.5
#define HARNESS_COMMIT_DELAY_SECONDS 8.0
#define HARNESS_SILENCE_LIMIT_SECONDS 20.0

#define HARNESS_SURFACES 4u
#define HARNESS_PAGE_BGRA 0xff004000u
#define HARNESS_SECOND_PAGE_BGRA 0xff008000u
#define HARNESS_LOOP_SECONDS 2.0
#define HARNESS_LOOP_REST_SECONDS 1.0
#define HARNESS_LOOP_PICTURES 20u
#define HARNESS_OPEN_PAINTS 1u
#define HARNESS_SLOW_RETRIES 4u
#define HARNESS_HIDDEN_WORK_SECONDS 10.0
#define HARNESS_REFRESH_SECONDS 1u
#define HARNESS_REFRESH_REST_SECONDS 2.0
#define HARNESS_REFRESH_PICTURES 2u
#define HARNESS_AFTER_LIMIT_SECONDS 10.05
#define HARNESS_COLOR_ROUNDING 2
#define HARNESS_CLOSED_PAGE_SECONDS 1.0
#define HARNESS_SCREEN_TIME_DELAY_NS (500 * (int64_t)NSEC_PER_MSEC)

#define EXPECT(condition) \
    do { \
        if (!(condition)) { \
            fprintf(stderr, "%s:%d expected %s\n", __FILE__, __LINE__, #condition); \
            exit(1); \
        } \
    } while (0)

typedef struct HarnessPicture {
    uint64_t sequence;
    uint32_t bgra;
} HarnessPicture;

static NSString *const HARNESS_PAGE = @"data:text/html,<html><body style='margin:0;background:rgb(0,64,0)'><script>"
    "function f(){requestAnimationFrame(f)}f()</script></body></html>";

static NSString *const HARNESS_MOVING_PAGE = @"data:text/html,<html><body style='margin:0'><script>let n=0;"
    "function f(){n++;document.body.style.background=`rgb(200,${n&127},0)`;requestAnimationFrame(f)}f()</script></body></html>";

static NSString *const HARNESS_SOUND_PAGE = @"data:text/html,<html><body style='margin:0;background:rgb(0,64,0)'><script>"
    "let c=new AudioContext(),o=c.createOscillator(),g=c.createGain();g.gain.value=0.0005;o.connect(g);g.connect(c.destination);"
    "o.start();c.resume();function f(){requestAnimationFrame(f)}f()</script></body></html>";

static NSString *const HARNESS_TICKING_PAGE = @"data:text/html,<html><script>"
    "setInterval(()=>window.webkit.messageHandlers.bloody.postMessage('tick'),1000)</script></html>";

static NSString *const HARNESS_HELD_PAGE = @"data:text/html,<html><body style='margin:0;background:rgb(0,64,0)'><script>"
    "let c=new AudioContext(),o=c.createOscillator(),g=c.createGain();g.gain.value=0.0005;o.connect(g);g.connect(c.destination);"
    "o.start();c.resume();let n=0;function f(){n++;document.body.style.background=`rgb(200,${n&127},0)`;requestAnimationFrame(f)}f();"
    "window.obsstudio.onVisibilityChange=v=>window.webkit.messageHandlers.bloody.postMessage(v?'shown':'hide')</script></body></html>";

static HarnessPicture harness_picture(uint64_t source) {
    BhSourceFrame frames[8];
    uint64_t count = bh_sources_latch(frames, 8u);
    HarnessPicture picture = {0u, 0u};
    for (uint64_t index = 0u; index < count; ++index) {
        if (frames[index].source == source) {
            BhMacTexture *texture = bh_mac_lookup(frames[index].texture, BhMacTexture.class);
            IOSurfaceRef surface = texture->primary.iosurface;
            IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL);
            const uint8_t *pixels = IOSurfaceGetBaseAddress(surface);
            memcpy(&picture.bgra, pixels + IOSurfaceGetBytesPerRow(surface) * (HARNESS_HEIGHT / 2u) + HARNESS_WIDTH * 2u, 4u);
            IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
            picture.sequence = frames[index].seq;
        }
    }
    return picture;
}

static BOOL harness_wait(double seconds, BOOL (^reached)(void)) {
    uint64_t deadline = bh_now_ns() + (uint64_t)(seconds * 1e9);
    while (!reached()) {
        if (bh_now_ns() >= deadline) {
            return NO;
        }
        @autoreleasepool {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
        }
    }
    return YES;
}

static void harness_run(double seconds) {
    harness_wait(seconds, ^BOOL {
        return NO;
    });
}

static uint64_t harness_open(NSString *address, WKWebView *__strong *web) {
    NSSet<NSWindow *> *before = [NSSet setWithArray:NSApp.windows ?: @[]];
    BhWebDesc desc = {.engine = BH_ENGINE_WEBKIT, .w = HARNESS_WIDTH, .h = HARNESS_HEIGHT, .fps = 60u};
    NSData *url = [address dataUsingEncoding:NSUTF8StringEncoding];
    uint64_t source = bh_web_open(&desc, url.bytes, url.length);
    EXPECT(source != 0u);
    for (NSWindow *window in NSApp.windows) {
        if (![before containsObject:window] && [window.contentView isKindOfClass:WKWebView.class]) {
            *web = (WKWebView *)window.contentView;
        }
    }
    EXPECT(*web != nil);
    return source;
}

static void harness_kill_page(WKWebView *web) {
    SEL identifier = NSSelectorFromString(@"_webProcessIdentifier");
    EXPECT([web respondsToSelector:identifier]);
    pid_t process = ((pid_t (*)(id, SEL))[web methodForSelector:identifier])(web, identifier);
    EXPECT(process > 1);
    EXPECT(kill(process, SIGKILL) == 0);
}

static uint64_t harness_open_painted(WKWebView *__strong *web) {
    uint64_t source = harness_open(HARNESS_PAGE, web);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return harness_picture(source).sequence != 0u;
    }));
    return source;
}

static void harness_check_death_during_wake(void) {
    WKWebView *web = nil;
    uint64_t source = harness_open_painted(&web);
    EXPECT(bh_source_active(source, 0u) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return web.hidden;
    }));
    harness_run(0.2);
    HarnessPicture last = harness_picture(source);
    EXPECT(bh_source_active(source, 1u) == 1u);
    harness_kill_page(web);
    harness_run(0.5);
    for (uint32_t round = 0u; round < 2u; ++round) {
        EXPECT(bh_source_active(source, 0u) == 1u);
        EXPECT(harness_wait(HARNESS_LIMIT_SECONDS, ^BOOL {
            return web.hidden;
        }));
        EXPECT(harness_picture(source).bgra == last.bgra);
        EXPECT(bh_source_active(source, 1u) == 1u);
        EXPECT(!web.hidden);
        harness_run(0.2);
        EXPECT(harness_picture(source).bgra == last.bgra);
    }
    EXPECT(bh_web_command(source, BH_WEB_CMD_RELOAD, NULL, 0u) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return harness_picture(source).sequence > last.sequence;
    }));
    EXPECT(harness_picture(source).bgra == last.bgra);
}

typedef struct HarnessServer {
    int listener;
    uint16_t port;
    dispatch_semaphore_t stop;
    dispatch_semaphore_t stopped;
} HarnessServer;

static HarnessServer harness_serve_slow_page(double commitDelay) {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof(address);
    EXPECT(bind(listener, (struct sockaddr *)&address, size) == 0 && listen(listener, 4) == 0);
    EXPECT(getsockname(listener, (struct sockaddr *)&address, &size) == 0);
    HarnessServer server = {
        .listener = listener,
        .port = ntohs(address.sin_port),
        .stop = dispatch_semaphore_create(0),
        .stopped = dispatch_semaphore_create(0),
    };
    [NSThread detachNewThreadWithBlock:^{
        int client = accept(listener, NULL, NULL);
        static const char answer[] = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 99999\r\n\r\n<html><body>slow";
        dispatch_time_t commit = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(commitDelay * 1e9));
        if (client >= 0) {
            if (dispatch_semaphore_wait(server.stop, commit) != 0) {
                send(client, answer, sizeof(answer) - 1u, 0);
                dispatch_semaphore_wait(server.stop, DISPATCH_TIME_FOREVER);
            }
            close(client);
        }
        dispatch_semaphore_signal(server.stopped);
    }];
    return server;
}

static void harness_stop_server(HarnessServer server) {
    dispatch_semaphore_signal(server.stop);
    shutdown(server.listener, SHUT_RDWR);
    close(server.listener);
    dispatch_semaphore_wait(server.stopped, dispatch_time(DISPATCH_TIME_NOW, 5 * (int64_t)NSEC_PER_SEC));
}

static void harness_check_hidden_work_limit(void) {
    WKWebView *blocked = nil;
    uint64_t blockedSource = harness_open_painted(&blocked);
    EXPECT(bh_source_active(blockedSource, 0u) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return blocked.hidden;
    }));
    static const char hang[] = "while(true){}";
    EXPECT(bh_source_active(blockedSource, 1u) == 1u);
    EXPECT(bh_web_command(blockedSource, BH_WEB_CMD_EVAL_JS, (const uint8_t *)hang, sizeof(hang) - 1u) == 1u);
    EXPECT(bh_source_active(blockedSource, 0u) == 1u);

    WKWebView *slow = nil;
    HarnessServer server = harness_serve_slow_page(HARNESS_COMMIT_DELAY_SECONDS);
    uint64_t slowSource = harness_open([NSString stringWithFormat:@"http://127.0.0.1:%u/", server.port], &slow);
    EXPECT(bh_source_active(slowSource, 0u) == 1u);
    EXPECT(!slow.hidden);
    BOOL rested = harness_wait(HARNESS_LIMIT_SECONDS, ^BOOL {
        return blocked.hidden && slow.hidden;
    });
    BOOL blockedRests = blocked.hidden;
    BOOL slowRests = slow.hidden && slow.loading;
    harness_kill_page(blocked);
    harness_stop_server(server);
    EXPECT(blockedRests);
    EXPECT(slowRests);
    EXPECT(rested);
}

static void harness_navigate(uint64_t source, NSString *address) {
    NSData *url = [address dataUsingEncoding:NSUTF8StringEncoding];
    EXPECT(bh_web_command(source, BH_WEB_CMD_NAVIGATE, url.bytes, url.length) == 1u);
}

static IOSurfaceRef harness_surface(uint64_t source) {
    BhSourceFrame frames[8];
    uint64_t count = bh_sources_latch(frames, 8u);
    for (uint64_t index = 0u; index < count; ++index) {
        if (frames[index].source == source) {
            BhMacTexture *texture = bh_mac_lookup(frames[index].texture, BhMacTexture.class);
            return texture->primary.iosurface;
        }
    }
    return NULL;
}

static NSDictionary *harness_occupy_surfaces(uint64_t source) {
    NSMutableDictionary *occupied = [NSMutableDictionary dictionary];
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        IOSurfaceRef surface = harness_surface(source);
        if (surface != NULL && occupied[@(IOSurfaceGetID(surface))] == nil) {
            IOSurfaceIncrementUseCount(surface);
            occupied[@(IOSurfaceGetID(surface))] = (__bridge id)surface;
        }
        return occupied.count == HARNESS_SURFACES;
    }));
    return occupied;
}

static void harness_check_occupied_surfaces(void) {
    WKWebView *web = nil;
    uint64_t source = harness_open(HARNESS_MOVING_PAGE, &web);
    NSDictionary *occupied = harness_occupy_surfaces(source);
    EXPECT(bh_source_active(source, 0u) == 1u);
    harness_navigate(source, HARNESS_PAGE);
    harness_run(2.0);
    for (id surface in occupied.allValues) {
        IOSurfaceDecrementUseCount((__bridge IOSurfaceRef)surface);
    }
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return web.hidden;
    }));
    EXPECT(harness_picture(source).bgra == HARNESS_PAGE_BGRA);
}

static uint32_t g_failing_paints;
static uint32_t g_open_paints;
static uint32_t g_most_open_paints;
static NSMutableArray<dispatch_block_t> *g_held_answers;

static void harness_watch_paints(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SEL call = @selector(callAsyncJavaScript:arguments:inFrame:inContentWorld:completionHandler:);
        Method method = class_getInstanceMethod(WKWebView.class, call);
        typedef void (^Finish)(id, NSError *);
        typedef void (*Call)(id, SEL, NSString *, NSDictionary *, WKFrameInfo *, WKContentWorld *, Finish);
        Call original = (Call)method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(WKWebView *web, NSString *body, NSDictionary *arguments,
                                                                        WKFrameInfo *frame, WKContentWorld *world, Finish finish) {
            g_open_paints += 1u;
            g_most_open_paints = MAX(g_most_open_paints, g_open_paints);
            Finish counted = ^(id result, NSError *error) {
                g_open_paints -= 1u;
                if (g_held_answers == nil) {
                    finish(result, error);
                } else {
                    [g_held_answers addObject:^{
                        finish(result, error);
                    }];
                }
            };
            if (g_failing_paints == 0u) {
                original(web, call, body, arguments, frame, world, counted);
                return;
            }
            g_failing_paints -= 1u;
            dispatch_async(dispatch_get_main_queue(), ^{
                counted(nil, [NSError errorWithDomain:WKErrorDomain code:WKErrorUnknown userInfo:nil]);
            });
        }));
    });
}

static void harness_fail_paints(uint32_t count) {
    harness_watch_paints();
    g_failing_paints = count;
}

static NSURL *harness_write_looping_pages(uint32_t delay) {
    NSURL *directory = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
        URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    EXPECT([NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil]);
    for (NSArray<NSString *> *page in @[@[@"first.html", @"second.html", @"64"], @[@"second.html", @"first.html", @"128"]]) {
        NSString *text = [NSString stringWithFormat:@"<html><head><meta http-equiv='refresh' content='%u;url=%@'></head>"
            "<body style='margin:0;background:rgb(0,%@,0)'></body></html>", delay, page[1], page[2]];
        EXPECT([text writeToURL:[directory URLByAppendingPathComponent:page[0]] atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    }
    return directory;
}

static BOOL harness_matches_color(uint32_t shown, uint32_t expected) {
    for (uint32_t shift = 0u; shift < 32u; shift += 8u) {
        int32_t difference = (int32_t)((shown >> shift) & 0xffu) - (int32_t)((expected >> shift) & 0xffu);
        if (abs(difference) > HARNESS_COLOR_ROUNDING) {
            return NO;
        }
    }
    return YES;
}

static BOOL harness_shows_looping_page(uint64_t source) {
    uint32_t bgra = harness_picture(source).bgra;
    return harness_matches_color(bgra, HARNESS_PAGE_BGRA) || harness_matches_color(bgra, HARNESS_SECOND_PAGE_BGRA);
}

static void harness_expect_looping_pictures(uint64_t source) {
    uint64_t before = harness_picture(source).sequence;
    harness_run(HARNESS_LOOP_SECONDS);
    uint64_t pictures = harness_picture(source).sequence - before;
    printf("%llu pictures, at most %u open paints\n", pictures, g_most_open_paints);
    EXPECT(pictures >= HARNESS_LOOP_PICTURES);
    EXPECT(g_most_open_paints <= HARNESS_OPEN_PAINTS);
}

static void harness_check_visible_loop(void) {
    WKWebView *web = nil;
    harness_watch_paints();
    NSURL *directory = harness_write_looping_pages(0u);
    uint64_t source = harness_open([directory URLByAppendingPathComponent:@"first.html"].absoluteString, &web);
    harness_expect_looping_pictures(source);
    EXPECT(bh_source_active(source, 0u) == 1u);
    harness_run(1.0);
    EXPECT(bh_source_active(source, 1u) == 1u);
    harness_expect_looping_pictures(source);
    bh_source_close(source);
    EXPECT([NSFileManager.defaultManager removeItemAtURL:directory error:nil]);
}

static void harness_check_hidden_loop(void) {
    WKWebView *web = nil;
    harness_watch_paints();
    NSURL *directory = harness_write_looping_pages(0u);
    uint64_t source = harness_open_painted(&web);
    EXPECT(bh_source_active(source, 0u) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return web.hidden;
    }));
    harness_navigate(source, [directory URLByAppendingPathComponent:@"first.html"].absoluteString);
    __block uint64_t worked = bh_now_ns();
    EXPECT(harness_wait(HARNESS_LIMIT_SECONDS, ^BOOL {
        EXPECT(harness_shows_looping_page(source));
        worked = web.hidden ? worked : bh_now_ns();
        return bh_now_ns() - worked >= (uint64_t)(HARNESS_LOOP_REST_SECONDS * 1e9);
    }));
    EXPECT(g_most_open_paints <= HARNESS_OPEN_PAINTS);
    EXPECT(bh_source_active(source, 1u) == 1u);
    harness_expect_looping_pictures(source);
    bh_source_close(source);
    EXPECT([NSFileManager.defaultManager removeItemAtURL:directory error:nil]);
}

static void harness_check_hidden_refreshes(void) {
    WKWebView *web = nil;
    NSURL *directory = harness_write_looping_pages(HARNESS_REFRESH_SECONDS);
    uint64_t source = harness_open_painted(&web);
    EXPECT(bh_source_active(source, 0u) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return web.hidden;
    }));
    uint64_t opened = harness_picture(source).sequence;
    harness_navigate(source, [directory URLByAppendingPathComponent:@"first.html"].absoluteString);
    uint64_t limit = bh_now_ns() + (uint64_t)(HARNESS_HIDDEN_WORK_SECONDS * 1e9);
    __block BOOL refreshed = NO;
    EXPECT(harness_wait(HARNESS_LIMIT_SECONDS, ^BOOL {
        refreshed = refreshed || harness_matches_color(harness_picture(source).bgra, HARNESS_SECOND_PAGE_BGRA);
        return bh_now_ns() >= limit && web.hidden;
    }));
    EXPECT(refreshed);
    EXPECT(harness_picture(source).sequence >= opened + HARNESS_REFRESH_PICTURES);
    harness_wait(HARNESS_REFRESH_REST_SECONDS, ^BOOL {
        EXPECT(web.hidden);
        return NO;
    });
    EXPECT(harness_shows_looping_page(source));
    bh_source_close(source);
    EXPECT([NSFileManager.defaultManager removeItemAtURL:directory error:nil]);
}

static BOOL harness_polls_web_state(uint32_t state) {
    BhEvent events[32];
    uint64_t count = bh_events_poll(events, 32u);
    BOOL found = NO;
    for (uint64_t index = 0u; index < count; ++index) {
        found = found || (events[index].kind == BH_EV_WEB_STATE && events[index].code == state);
    }
    return found;
}

static void harness_check_stalled_load(void) {
    WKWebView *web = nil;
    uint64_t source = harness_open_painted(&web);
    EXPECT(bh_source_active(source, 0u) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return web.hidden && !web.loading;
    }));
    while (harness_polls_web_state(BH_WEB_STATE_LOADING)) {
    }
    HarnessServer server = harness_serve_slow_page(HARNESS_REST_SECONDS);
    harness_navigate(source, [NSString stringWithFormat:@"http://127.0.0.1:%u/", server.port]);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return harness_polls_web_state(BH_WEB_STATE_LOADING);
    }));
    uint64_t past = bh_now_ns() + (uint64_t)(HARNESS_AFTER_LIMIT_SECONDS * 1e9);
    EXPECT(harness_wait(HARNESS_LIMIT_SECONDS, ^BOOL {
        return bh_now_ns() >= past && web.hidden;
    }));
    [web.navigationDelegate webView:web didStartProvisionalNavigation:nil];
    BOOL rests = web.hidden;
    harness_stop_server(server);
    EXPECT(rests);
    bh_source_close(source);
}

static void harness_check_failed_paint(void) {
    WKWebView *web = nil;
    uint64_t source = harness_open(HARNESS_MOVING_PAGE, &web);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return harness_picture(source).sequence > 2u;
    }));
    EXPECT(bh_source_active(source, 0u) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return web.hidden;
    }));
    harness_fail_paints(12u);
    harness_navigate(source, HARNESS_PAGE);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return !web.hidden;
    }));
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return web.hidden;
    }));
    EXPECT(g_failing_paints == 0u);
    EXPECT(harness_picture(source).bgra == HARNESS_PAGE_BGRA);
}

static void harness_check_emptied_page(void) {
    WKWebView *web = nil;
    uint64_t source = harness_open_painted(&web);
    EXPECT(bh_source_active(source, 0u) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return web.hidden;
    }));
    HarnessServer server = harness_serve_slow_page(0.0);
    harness_navigate(source, [NSString stringWithFormat:@"http://127.0.0.1:%u/", server.port]);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return !web.hidden && [web.URL.host isEqualToString:@"127.0.0.1"];
    }));
    harness_run(1.0);
    EXPECT(!web.hidden);
    HarnessPicture last = harness_picture(source);
    harness_fail_paints(UINT32_MAX);
    for (CALayer *layer in web.layer.sublayers.copy) {
        [layer removeFromSuperlayer];
    }
    [web.navigationDelegate webView:web didFinishNavigation:nil];
    harness_run(0.5);
    EXPECT(harness_picture(source).bgra == last.bgra && last.bgra == HARNESS_PAGE_BGRA);
    EXPECT(harness_wait(HARNESS_LIMIT_SECONDS, ^BOOL {
        return web.hidden;
    }));
    EXPECT(harness_picture(source).bgra == last.bgra);
    harness_stop_server(server);
}

static uint64_t harness_open_hidden(WKWebView *__strong *web) {
    uint64_t source = harness_open_painted(web);
    WKWebView *opened = *web;
    EXPECT(bh_source_active(source, 0u) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return opened.hidden;
    }));
    return source;
}

static void harness_check_failing_paints(void) {
    WKWebView *web = nil;
    harness_fail_paints(UINT32_MAX);
    uint64_t source = harness_open(HARNESS_PAGE, &web);
    EXPECT(bh_source_active(source, 0u) == 1u);
    harness_run(0.5);
    EXPECT(harness_picture(source).sequence == 0u);
    EXPECT(bh_source_active(source, 1u) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return harness_picture(source).bgra == HARNESS_PAGE_BGRA;
    }));
    harness_run(1.0);
    uint32_t failing = g_failing_paints;
    uint64_t sequence = harness_picture(source).sequence;
    harness_run(HARNESS_LOOP_SECONDS);
    printf("%u failed paints, %llu pictures\n", failing - g_failing_paints, harness_picture(source).sequence - sequence);
    EXPECT(failing - g_failing_paints <= HARNESS_SLOW_RETRIES);
    EXPECT(harness_picture(source).sequence - sequence <= 1u);
}

static void harness_check_old_failure(void) {
    WKWebView *web = nil;
    uint64_t source = harness_open_hidden(&web);
    HarnessServer first = harness_serve_slow_page(HARNESS_COMMIT_DELAY_SECONDS);
    HarnessServer second = harness_serve_slow_page(HARNESS_COMMIT_DELAY_SECONDS);
    NSURL *old = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%u/", first.port]];
    WKNavigation *cancelled = [web loadRequest:[NSURLRequest requestWithURL:old]];
    harness_run(0.3);
    harness_navigate(source, [NSString stringWithFormat:@"http://127.0.0.1:%u/", second.port]);
    harness_run(0.3);
    EXPECT(!web.hidden && web.loading);
    [web.navigationDelegate webView:web didFailProvisionalNavigation:cancelled
                          withError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]];
    [web.navigationDelegate webView:web didFailNavigation:cancelled
                          withError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]];
    harness_run(1.0);
    BOOL works = !web.hidden && web.loading;
    harness_stop_server(first);
    harness_stop_server(second);
    EXPECT(works);
}

static void harness_release_answers(void) {
    NSArray<dispatch_block_t> *answers = g_held_answers.copy;
    [g_held_answers removeAllObjects];
    for (dispatch_block_t answer in answers) {
        answer();
    }
}

static BOOL harness_shows_held_page(uint64_t source) {
    uint32_t bgra = harness_picture(source).bgra;
    return (bgra & 0xfff000fcu) == 0xffc00000u;
}

static void harness_check_newest_paint(void) {
    WKWebView *web = nil;
    harness_watch_paints();
    uint64_t source = harness_open_hidden(&web);
    g_held_answers = [NSMutableArray array];
    BOOL (^answered)(void) = ^BOOL {
        return g_held_answers.count > 0u && !web.loading;
    };
    harness_navigate(source, HARNESS_MOVING_PAGE);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, answered));
    harness_release_answers();
    EXPECT(harness_wait(HARNESS_REST_SECONDS, answered));
    [web.navigationDelegate webView:web didCommitNavigation:nil];
    harness_release_answers();
    harness_run(0.3);
    EXPECT(!web.hidden);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, answered));
    harness_release_answers();
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return web.hidden;
    }));
    EXPECT(harness_shows_held_page(source));
}

static void harness_check_awake_settings(void) {
    WKWebView *web = nil;
    (void)harness_open_painted(&web);
    WKPreferences *preferences = web.configuration.preferences;
    SEL throttled = NSSelectorFromString(@"_hiddenPageDOMTimerThrottlingEnabled");
    EXPECT(preferences.inactiveSchedulingPolicy == WKInactiveSchedulingPolicyNone);
    EXPECT([preferences respondsToSelector:throttled]);
    EXPECT(!((BOOL (*)(id, SEL))[preferences methodForSelector:throttled])(preferences, throttled));
}

static void harness_check_silent_hide(double seconds) {
    WKWebView *web = nil;
    uint64_t source = harness_open(HARNESS_TICKING_PAGE, &web);
    __block uint64_t ticks = 0u;
    BOOL (^ticked)(void) = ^BOOL {
        BhEvent events[32];
        uint64_t count = bh_events_poll(events, 32u);
        uint64_t before = ticks;
        for (uint64_t index = 0u; index < count; ++index) {
            ticks += events[index].kind == BH_EV_WEB_STATE && events[index].code == BH_WEB_STATE_MESSAGE ? 1u : 0u;
        }
        return ticks > before;
    };
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ticked));
    EXPECT(bh_source_active(source, 0u) == 1u);
    uint64_t end = bh_now_ns() + (uint64_t)(seconds * 1e9);
    while (bh_now_ns() < end) {
        EXPECT(harness_wait(HARNESS_SILENCE_LIMIT_SECONDS, ticked));
    }
    EXPECT(web.hidden);
    printf("silent page hidden for %.0f s ticked %llu times\n", seconds, ticks);
}

static BOOL harness_plays_audio(WKWebView *web) {
    SEL playing = NSSelectorFromString(@"_isPlayingAudio");
    EXPECT([web respondsToSelector:playing]);
    return ((BOOL (*)(id, SEL))[web methodForSelector:playing])(web, playing);
}

static void harness_check_muted_sound(void) {
    WKWebView *web = nil;
    uint64_t source = harness_open(HARNESS_SOUND_PAGE, &web);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return harness_picture(source).sequence != 0u && harness_plays_audio(web);
    }));
    EXPECT(bh_web_command(source, BH_WEB_CMD_SET_MUTED, (const uint8_t *)"1", 1u) == 0u);
    for (uint32_t round = 0u; round < 2u; ++round) {
        EXPECT(bh_web_command(source, BH_WEB_CMD_SET_MUTED, &(uint8_t){1u}, 1u) == 1u);
        EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
            return !harness_plays_audio(web);
        }));
        harness_run(0.3);
        EXPECT(!harness_plays_audio(web) && harness_picture(source).sequence != 0u);
        EXPECT(bh_web_command(source, BH_WEB_CMD_SET_MUTED, &(uint8_t){0u}, 1u) == 1u);
        EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
            return harness_plays_audio(web);
        }));
    }
    bh_source_close(source);
}

static NSString *harness_visibility_changes(double seconds) {
    NSMutableString *changes = [NSMutableString string];
    harness_wait(seconds, ^BOOL {
        BhEvent events[32];
        uint64_t count = bh_events_poll(events, 32u);
        for (uint64_t index = 0u; index < count; ++index) {
            if (events[index].kind == BH_EV_WEB_STATE && events[index].code == BH_WEB_STATE_MESSAGE) {
                [changes appendString:events[index].a == 5u ? @"shown " : @"hidden "];
            }
        }
        return NO;
    });
    return changes;
}

static void harness_mute(uint64_t source, WKWebView *web, uint8_t muted) {
    EXPECT(bh_web_command(source, BH_WEB_CMD_SET_MUTED, &muted, 1u) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return harness_plays_audio(web) == (muted == 0u);
    }));
}

static void harness_check_muted_hold(void) {
    WKWebView *web = nil;
    uint64_t source = harness_open(HARNESS_HELD_PAGE, &web);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return harness_shows_held_page(source) && harness_plays_audio(web);
    }));
    for (uint32_t round = 0u; round < 2u; ++round) {
        harness_mute(source, web, 1u);
        uint64_t held = harness_picture(source).sequence;
        EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
            EXPECT(!web.hidden && harness_shows_held_page(source));
            return harness_picture(source).sequence >= held + 60u;
        }));
        EXPECT(bh_source_active(source, 1u) == 1u);
        harness_mute(source, web, 0u);
        EXPECT([harness_visibility_changes(0.5) isEqualToString:@""]);

        harness_mute(source, web, 1u);
        EXPECT(bh_source_active(source, 0u) == 1u);
        EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
            EXPECT(harness_shows_held_page(source));
            return web.hidden;
        }));
        uint64_t rested = harness_picture(source).sequence;
        EXPECT(bh_source_active(source, 1u) == 1u);
        harness_mute(source, web, 0u);
        EXPECT([harness_visibility_changes(1.0) isEqualToString:@"hidden shown "]);
        EXPECT(harness_shows_held_page(source) && harness_picture(source).sequence > rested);
    }
    bh_source_close(source);
}

static _Atomic uint32_t g_style_requests;

static uint16_t harness_serve_styled_page(void) {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof(address);
    EXPECT(bind(listener, (struct sockaddr *)&address, size) == 0 && listen(listener, 16) == 0);
    EXPECT(getsockname(listener, (struct sockaddr *)&address, &size) == 0);
    [NSThread detachNewThreadWithBlock:^{
        for (;;) {
            int client = accept(listener, NULL, NULL);
            struct timeval limit = {.tv_sec = 1};
            char request[4096] = {0};
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof(limit));
            if (recv(client, request, sizeof(request) - 1u, 0) > 0) {
                BOOL style = strncmp(request, "GET /style", 10) == 0;
                atomic_fetch_add(&g_style_requests, style ? 1u : 0u);
                const char *answer = style
                    ? "HTTP/1.1 404 Not Found\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
                    : "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Type: text/html\r\n"
                      "Content-Length: 19\r\n\r\n<html><body></body>";
                send(client, answer, strlen(answer), 0);
            }
            close(client);
        }
    }];
    return ntohs(address.sin_port);
}

static void harness_check_closed_page_requests(void) {
    WKWebView *web = nil;
    uint16_t port = harness_serve_styled_page();
    uint64_t source = harness_open([NSString stringWithFormat:@"http://127.0.0.1:%u/", port], &web);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return harness_picture(source).sequence != 0u && !web.loading;
    }));
    NSData *css = [[NSString stringWithFormat:@"@import url('http://127.0.0.1:%u/style.css');"
        "body{background-image:url('http://127.0.0.1:%u/style.png')}", port, port] dataUsingEncoding:NSUTF8StringEncoding];
    EXPECT(bh_web_command(source, BH_WEB_CMD_SET_CSS, css.bytes, css.length) == 1u);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return atomic_load(&g_style_requests) >= 2u;
    }));
    harness_run(HARNESS_CLOSED_PAGE_SECONDS);
    uint32_t before = atomic_load(&g_style_requests);
    bh_source_close(source);
    harness_run(HARNESS_CLOSED_PAGE_SECONDS);
    uint32_t late = atomic_load(&g_style_requests) - before;
    printf("%u custom CSS requests while open, %u after the close\n", before, late);
    EXPECT(late == 0u);
}

static void harness_fail_without_screen_time(const char *cause) {
    fprintf(stderr, "close-before-screen-time cannot run on macOS %s: %s. Check if WebKit still needs the delayed release.\n",
            NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String, cause);
    exit(1);
}

static void harness_replace_screen_time_call(NSString *name, void (^replacement)(id observer, dispatch_block_t original)) {
    SEL call = NSSelectorFromString(name);
    Method method = class_getInstanceMethod(NSClassFromString(@"STScreenTimeConfigurationObserver"), call);
    if (method == NULL) {
        harness_fail_without_screen_time("the class STScreenTimeConfigurationObserver or its methods are absent");
    }
    void (*original)(id, SEL) = (void (*)(id, SEL))method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(id observer) {
        replacement(observer, ^{
            original(observer, call);
        });
    }));
}

static void harness_check_close_before_screen_time(void) {
    __block uint64_t source = 0u;
    __block uint32_t removals = 0u;
    __block uint32_t unsettledRemovals = 0u;
    [[NSBundle bundleWithPath:@"/System/Library/Frameworks/ScreenTime.framework"] load];
    harness_replace_screen_time_call(@"startObserving", ^(id observer, dispatch_block_t original) {
        (void)observer;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, HARNESS_SCREEN_TIME_DELAY_NS), dispatch_get_main_queue(), original);
        dispatch_async(dispatch_get_main_queue(), ^{
            bh_source_close(source);
            source = 0u;
        });
    });
    harness_replace_screen_time_call(@"stopObserving", ^(id observer, dispatch_block_t original) {
        unsettledRemovals += [observer valueForKey:@"configuration"] == nil ? 1u : 0u;
        original();
        removals += 1u;
    });
    __weak WKWebView *closed = nil;
    HarnessServer server = harness_serve_slow_page(0.0);
    @autoreleasepool {
        WKWebView *web = nil;
        source = harness_open([NSString stringWithFormat:@"http://127.0.0.1:%u/", server.port], &web);
        closed = web;
        if (!harness_wait(HARNESS_REST_SECONDS, ^BOOL {
                web.hidden = !web.hidden;
                return source == 0u;
            })) {
            harness_fail_without_screen_time("WebKit added no Screen Time observer to an http page");
        }
    }
    harness_stop_server(server);
    EXPECT(harness_wait(HARNESS_REST_SECONDS, ^BOOL {
        return removals > 0u && closed == nil;
    }));
    printf("%u Screen Time observers removed, %u before their settings arrived\n", removals, unsettledRemovals);
    EXPECT(removals == 1u && unsettledRemovals == 0u);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        BhInit init = {.abi = BH_ABI_VERSION};
        EXPECT(argc >= 2 && bh_init(&init) == 1u);
        if (strcmp(argv[1], "death-during-wake") == 0) {
            harness_check_death_during_wake();
        } else if (strcmp(argv[1], "hidden-work-limit") == 0) {
            harness_check_hidden_work_limit();
        } else if (strcmp(argv[1], "occupied-surfaces") == 0) {
            harness_check_occupied_surfaces();
        } else if (strcmp(argv[1], "failed-paint") == 0) {
            harness_check_failed_paint();
        } else if (strcmp(argv[1], "emptied-page") == 0) {
            harness_check_emptied_page();
        } else if (strcmp(argv[1], "visible-loop") == 0) {
            harness_check_visible_loop();
        } else if (strcmp(argv[1], "hidden-loop") == 0) {
            harness_check_hidden_loop();
        } else if (strcmp(argv[1], "hidden-refreshes") == 0) {
            harness_check_hidden_refreshes();
        } else if (strcmp(argv[1], "stalled-load") == 0) {
            harness_check_stalled_load();
        } else if (strcmp(argv[1], "failing-paints") == 0) {
            harness_check_failing_paints();
        } else if (strcmp(argv[1], "old-failure") == 0) {
            harness_check_old_failure();
        } else if (strcmp(argv[1], "newest-paint") == 0) {
            harness_check_newest_paint();
        } else if (strcmp(argv[1], "awake-settings") == 0) {
            harness_check_awake_settings();
        } else if (strcmp(argv[1], "silent-hide") == 0 && argc == 3) {
            harness_check_silent_hide(atof(argv[2]));
        } else if (strcmp(argv[1], "muted-sound") == 0) {
            harness_check_muted_sound();
        } else if (strcmp(argv[1], "muted-hold") == 0) {
            harness_check_muted_hold();
        } else if (strcmp(argv[1], "close-before-screen-time") == 0) {
            harness_check_close_before_screen_time();
        } else if (strcmp(argv[1], "closed-page-requests") == 0) {
            harness_check_closed_page_requests();
        } else {
            return 2;
        }
        bh_shutdown();
    }
    return 0;
}
