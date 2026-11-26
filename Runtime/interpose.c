// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

// Loaded into every loupe host with DYLD_INSERT_LIBRARIES.
//
// Dynamic Type: an iOS app on the Mac gets CoreText's "iOS app on Mac" text
// style table, where every size category resolves to the default size. The
// iOS table is in CoreText too. These interposers ask for it, so UIFont,
// UIFontMetrics and SwiftUI text styles scale like on an iPhone. dyld applies
// interposing to callers in the shared cache, which is where UIKit and
// SwiftUI call from.
#include <CoreFoundation/CoreFoundation.h>

typedef const struct __CTFontDescriptor *CTFontDescriptorRef;
extern CTFontDescriptorRef CTFontDescriptorCreateWithTextStyleAndAttributes(CFStringRef style, CFStringRef size, CFDictionaryRef attributes);
// Private. On macOS 26/27 (checked on 26A434) the exported entry point keeps
// x3 and x4 for TDescriptorSource::GetTextStyleSize(…, double *, double *, …):
// two output pointers, both forwarded here explicitly.
extern double CTFontDescriptorGetTextStyleSize(CFStringRef style, CFStringRef size, int platform, double *out1, double *out2);
extern const CFStringRef kCTFontTextStylePlatformAttribute;

static int scaling = 1;   // LOUPE_DYNAMIC_TYPE=0 turns it off; so does a failed probe (loupe_dynamic_type_set)

void loupe_dynamic_type_set(int on) { scaling = on; }
int loupe_dynamic_type_enabled(void) { return scaling; }

static CTFontDescriptorRef loupe_create_with_text_style(CFStringRef style, CFStringRef size, CFDictionaryRef attributes) {
    if (!scaling) return CTFontDescriptorCreateWithTextStyleAndAttributes(style, size, attributes);
    CFMutableDictionaryRef m = attributes
        ? CFDictionaryCreateMutableCopy(NULL, 0, attributes)
        : CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    // 3 is the "iOS app on Mac" environment, whose table doesn't scale.
    CFDictionaryRemoveValue(m, CFSTR("NSCTFontTargetEnvironmentAttribute"));
    if (!CFDictionaryContainsKey(m, kCTFontTextStylePlatformAttribute)) {
        int ios = 0;
        CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &ios);
        CFDictionarySetValue(m, kCTFontTextStylePlatformAttribute, n);
        CFRelease(n);
    }
    CTFontDescriptorRef d = CTFontDescriptorCreateWithTextStyleAndAttributes(style, size, m);
    CFRelease(m);
    return d;
}

// UIFontMetrics asks for a style's size with the default platform (-1).
static double loupe_text_style_size(CFStringRef style, CFStringRef size, int platform, double *out1, double *out2) {
    return CTFontDescriptorGetTextStyleSize(style, size, (scaling && platform == -1) ? 0 : platform, out1, out2);
}

typedef struct { const void *replacement; const void *replacee; } loupe_interpose_t;
__attribute__((used)) static const loupe_interpose_t loupe_interposers[] __attribute__((section("__DATA,__interpose"))) = {
    { (const void *)loupe_create_with_text_style, (const void *)CTFontDescriptorCreateWithTextStyleAndAttributes },
    { (const void *)loupe_text_style_size, (const void *)CTFontDescriptorGetTextStyleSize },
};

extern void loupe_runtime_start(void);

__attribute__((constructor)) static void loupe_runtime_init(void) {
    const char *dt = getenv("LOUPE_DYNAMIC_TYPE");
    if (dt && dt[0] == '0') scaling = 0;
    loupe_runtime_start();
}
