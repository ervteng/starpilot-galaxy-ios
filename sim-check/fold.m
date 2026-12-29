#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <unistd.h>

typedef CFTypeRef (*MakeEvent)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, const uint8_t *, CFIndex, uint32_t);
typedef CFTypeRef (*MakeClient)(CFAllocatorRef, int, CFDictionaryRef);
typedef void (*Dispatch)(CFTypeRef, CFTypeRef);
typedef CFDataRef (*Serialize)(CFTypeRef, CFOptionFlags);

int main(int argc, char **argv) {
    @autoreleasepool {
        void *kit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        MakeEvent event = dlsym(kit, "IOHIDEventCreateVendorDefinedEvent");
        MakeClient client = dlsym(kit, "IOHIDEventSystemClientCreateWithType");
        Dispatch dispatch = dlsym(kit, "IOHIDEventSystemClientDispatchEvent");
        Serialize serialize = dlsym(kit, "IOCFSerialize");
        if (argc < 3 || !event || !client || !dispatch || !serialize) { fprintf(stderr, "fold: missing arguments or symbols\n"); return 2; }
        CFTypeRef system = client(NULL, 4, NULL);
        if (!system) { fprintf(stderr, "fold: no event client\n"); return 3; }
        void (^send)(NSString *, NSString *, id) = ^(NSString *source, NSString *type, id value) {
            for (NSString *provider in @[@"com.apple.Virtualization.VirtualMachines", @"com.apple.Virtualization"]) {
                NSDictionary *payload = @{@"provider": provider, @"source": source, @"type": type, @"value": value};
                CFDataRef data = serialize((__bridge CFTypeRef)payload, 1);
                if (!data) continue;
                CFTypeRef one = event(NULL, mach_absolute_time(), 0xFF61, 0x5B, 0, CFDataGetBytePtr(data), CFDataGetLength(data), 0);
                if (one) { dispatch(system, one); CFRelease(one); }
                CFRelease(data);
            }
        };
        if (strcmp(argv[1], "turn") == 0) send(@"orientation-picker-control", @"enum", @(argv[2]));
        else {
            double from = atof(argv[1]), to = atof(argv[2]);
            for (int i = 0; i <= 60; i++) { send(@"hinge-slider-control", @"range", @(from + (to - from) * i / 60)); usleep(16000); }
        }
        usleep(200000);
    }
    return 0;
}
