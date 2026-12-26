#import <WebKit/WebKit.h>
#include <arpa/inet.h>
#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>
#import "mac_internal.h"

#define HARNESS_WIDTH 320u
#define HARNESS_HEIGHT 180u
#define HARNESS_REST_SECONDS 5.0
#define HARNESS_LIMIT_SECONDS 11.5
#define HARNESS_COMMIT_DELAY_SECONDS 6u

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

static NSString *const HARNESS_SOUND_PAGE = @"data:text/html,<html><body style='margin:0;background:rgb(0,64,0)'><script>"
    "let c=new AudioContext(),o=c.createOscillator(),g=c.createGain();g.gain.value=0.0005;o.connect(g);g.connect(c.destination);"
    "o.start();c.resume();function f(){requestAnimationFrame(f)}f()</script></body></html>";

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

static uint16_t harness_serve_slow_page(void) {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof(address);
    EXPECT(bind(listener, (struct sockaddr *)&address, size) == 0 && listen(listener, 4) == 0);
    EXPECT(getsockname(listener, (struct sockaddr *)&address, &size) == 0);
    [NSThread detachNewThreadWithBlock:^{
        int client = accept(listener, NULL, NULL);
        static const char answer[] = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 99999\r\n\r\n<html><body>slow";
        sleep(HARNESS_COMMIT_DELAY_SECONDS);
        send(client, answer, sizeof(answer) - 1u, 0);
    }];
    return ntohs(address.sin_port);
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
    uint64_t slowSource = harness_open([NSString stringWithFormat:@"http://127.0.0.1:%u/", harness_serve_slow_page()], &slow);
    EXPECT(bh_source_active(slowSource, 0u) == 1u);
    EXPECT(!slow.hidden);
    BOOL rested = harness_wait(HARNESS_LIMIT_SECONDS, ^BOOL {
        return blocked.hidden && slow.hidden;
    });
    BOOL blockedRests = blocked.hidden;
    BOOL slowRests = slow.hidden;
    harness_kill_page(blocked);
    EXPECT(blockedRests);
    EXPECT(slowRests);
    EXPECT(rested && slow.loading);
}

static BOOL harness_plays_audio(WKWebView *web) {
    SEL playing = NSSelectorFromString(@"_isPlayingAudio");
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

int main(int argc, char **argv) {
    @autoreleasepool {
        BhInit init = {.abi = BH_ABI_VERSION};
        EXPECT(argc == 2 && bh_init(&init) == 1u);
        if (strcmp(argv[1], "death-during-wake") == 0) {
            harness_check_death_during_wake();
        } else if (strcmp(argv[1], "hidden-work-limit") == 0) {
            harness_check_hidden_work_limit();
        } else if (strcmp(argv[1], "muted-sound") == 0) {
            harness_check_muted_sound();
        } else {
            return 2;
        }
        bh_shutdown();
    }
    return 0;
}
