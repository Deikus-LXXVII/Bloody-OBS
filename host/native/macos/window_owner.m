#import <AppKit/AppKit.h>

#define OWNED_EDGE 64.0

int main(int argc, char **argv) {
    if (argc != 2) {
        return 2;
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0.0, 0.0, OWNED_EDGE, OWNED_EDGE)
                                                       styleMask:NSWindowStyleMaskTitled
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
        window.releasedWhenClosed = NO;
        window.ignoresMouseEvents = YES;
        window.title = @(argv[1]);
        [window orderFrontRegardless];
        NSFileHandle.fileHandleWithStandardInput.readabilityHandler = ^(NSFileHandle *input) {
            if (input.availableData.length == 0u) {
                exit(0);
            }
        };
        [NSApp run];
    }
    return 0;
}
