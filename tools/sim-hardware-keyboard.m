// Connects or disconnects the hardware keyboard of a booted simulator (what Simulator.app's I/O menu does),
// through CoreSimulator's SimDevice -setHardwareKeyboardEnabled:keyboardType:error: (there is no Simulator.app on the
// build Mac). 0 shows the software keyboard (AXe types through a hardware keyboard, which hides it); 1 restores it.
//   clang -fobjc-arc -framework Foundation tools/sim-hardware-keyboard.m -o build-input/sim-hardware-keyboard
//   build-input/sim-hardware-keyboard <udid> 0|1
// Caution (2026-12-01, not proven): each time "1" was set this way, the device's IO (screenshots, AXe touches,
// `simctl io enumerate`) hung a few minutes later, until CoreSimulatorService was killed (it ignored SIGTERM) and the
// device booted again. Use 0 for a software-keyboard check, then reboot the device rather than set 1.
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/message.h>
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 3) { fprintf(stderr, "usage: hwkb <udid> 0|1\n"); return 2; }
        if (!dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW)) { fprintf(stderr, "no CoreSimulator: %s\n", dlerror()); return 1; }
        NSString *developerDir = @"/Applications/Xcode.app/Contents/Developer";
        Class ctxClass = NSClassFromString(@"SimServiceContext");
        NSError *error = nil;
        id ctx = ((id (*)(id, SEL, NSString *, NSError **))objc_msgSend)(ctxClass, NSSelectorFromString(@"sharedServiceContextForDeveloperDir:error:"), developerDir, &error);
        if (!ctx) { fprintf(stderr, "context: %s\n", error.description.UTF8String); return 1; }
        id set = ((id (*)(id, SEL, NSError **))objc_msgSend)(ctx, NSSelectorFromString(@"defaultDeviceSetWithError:"), &error);
        NSDictionary *devices = [set valueForKey:@"devicesByUDID"];
        id device = devices[[[NSUUID alloc] initWithUUIDString:@(argv[1])]];
        if (!device) { fprintf(stderr, "no device %s\n", argv[1]); return 1; }
        SEL sel = NSSelectorFromString(@"setHardwareKeyboardEnabled:keyboardType:error:");
        if (![device respondsToSelector:sel]) { fprintf(stderr, "SimDevice has no setHardwareKeyboardEnabled:keyboardType:error:\n"); return 1; }
        BOOL ok = ((BOOL (*)(id, SEL, BOOL, unsigned char, NSError **))objc_msgSend)(device, sel, atoi(argv[2]) != 0, 0, &error);
        printf("%s\n", ok ? "ok" : error.description.UTF8String);
        return ok ? 0 : 1;
    }
}
