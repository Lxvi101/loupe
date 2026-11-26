# Can Loupe render iPhone-exact screens on a stock Mac?

**For arbitrary iOS apps, no reliable general solution was found.** A headless, SIP-enabled Mac can run the app’s own device code, produce an image at the iPhone’s native resolution, and reproduce individual iOS metrics. Its controls still execute the Mac’s implementations. For example, a device build retagged for Catalyst drew a 1206 × 2622 bitmap here. Changing its device, window and controller idioms to phone left the same switch at 63 × 28 points. A particular screen can match a particular iPhone screenshot. An exact claim needs a raw screenshot from the named iPhone and OS build under the same conditions.

**Engineering decision.** Keep Catalyst for the fast development loop. Fix the output scale and the CoreText calling convention first. Use stored physical-device captures to decide which additional corrections earn their maintenance cost. SimRun demonstrates a separate route to Simulator-class rendering without booting a simulated device. Its published implementation needs an installed Simulator runtime and SIP disabled. It offers no stock-Mac solution to the general requirement. [SimRun requirements](../../vendor/SimRun/README.md) · [Apple on Simulator GPU behavior](https://developer.apple.com/documentation/metal/developing-metal-apps-that-run-in-simulator)

## Evidence and scope

Measured on 2026-11-26, Apple Silicon arm64, 16 GiB, macOS 27.0.1 (26A434), Xcode 27.0 (27A266a), SIP enabled. Loupe source baseline `a9f0b5206d3c`, simless `c827034`, SimRun `f8557b3`. Only the scratch probes executed. The installed iOS 27.0 runtime (24A434) supplied **files for static inspection only**. No Simulator device, Simulator app, or Simulator-runtime process was used in these experiments. Physical-device pixels were unavailable. Comparisons below identify the reference and distinguish local results from earlier measurements. [Loupe architecture](../architecture.md) · [Engine notes](../engine-notes.md) · [Source studies](../sources/README.md)

### 1. The frameworks that actually execute

```sh
U=/System/iOSSupport/System/Library/PrivateFrameworks/UIKitCore.framework/Versions/A/UIKitCore
S=/System/iOSSupport/System/Library/Frameworks/SwiftUI.framework/Versions/A/SwiftUI
C=/System/Library/Frameworks/CoreText.framework/Versions/A/CoreText
xcrun dyld_info -platform -uuid "$U" "$S" "$C"
xcrun dyld_info -linked_dylibs /System/iOSSupport/System/Library/Frameworks/UIKit.framework/Versions/A/UIKit
```

| Image | Host cache platform and UUID | iOS 27.0 Simulator cache platform and UUID |
|---|---|---|
| UIKitCore | macCatalyst, `E09ACAD8-7A74-3E4E-9F26-EF73BBE054D0` | iOS-simulator, `E9CBEBE9-BFEE-3385-AF52-D32C606E46BE` |
| SwiftUI | macCatalyst, `F69C15E0-0595-3168-8074-700131059A77` | iOS-simulator, `7ED8494A-8115-307E-8AA8-7F431EACB085` |
| SwiftUICore | zippered macOS/Catalyst, `641D6FF5-405D-3C0B-9F98-2D8524FC484B` | iOS-simulator, `F15F494F-B1FF-392B-B682-B2F2DD366E23` |
| CoreText | zippered macOS/Catalyst, `D53BFD8D-65E8-389D-B9A5-1223E1EE9ACC` | iOS-simulator, `ADCA40E1-8462-3208-8D6A-D4C4D9C798F8` |

The UIKit umbrella re-exports iOSSupport’s UIKitCore. The host also has a separate macOS SwiftUI image. “Zippered” means one image supports both macOS and Catalyst. For the Simulator column, I located each image’s `__TEXT` address in `dyld_sim_shared_cache_arm64.map`, translated it through the cache mapping, and read its Mach-O `LC_BUILD_VERSION` and `LC_UUID`. All four reported platform 7. The iPhoneOS SDK’s UIKit framework contains headers, modules and `UIKit.tbd` linker metadata. Retagging changes the app’s load contract. It supplies neither those runtime implementations nor the device’s scene, compositor or GPU.

### 2. What changing the idiom and display scale buys

I compiled a small Objective-C UIKit app for the **device** SDK, retagged and signed the scratch bundle, and executed it directly. It had a scene manifest with an empty scene delegate and `LSBackgroundOnly`. Its app delegate created a separate, sceneless `UIWindow` with a 402 × 874 pt controller and never ordered it onscreen. For each case it set the controller’s idiom, compact horizontal size class and display scale, laid it out, queried `UISwitch.sizeThatFits` and `UIListContentConfiguration.cellConfiguration`, and called `drawViewHierarchyInRect:afterScreenUpdates:` into an explicitly scaled renderer. A second bundle used a distinct scratch bundle identifier and phone-only `UIDeviceFamily`. Both exited 0.

```sh
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
flock /tmp/loupe-build.lock xcrun clang -target arm64-apple-ios17.0 -isysroot "$sdk" \
  -fobjc-arc -fmodules -fmodules-cache-path="$PWD/modules" \
  -framework UIKit -framework Foundation -framework CoreGraphics metrics.m -o metrics-ios
xcrun vtool -set-build-version maccatalyst 17.0 27.0 -replace \
  -output Metrics.app/Metrics metrics-ios
codesign -f -s - Metrics.app
CFFIXED_USER_HOME="$PWD/profile" ./Metrics.app/Metrics
```

| App device families | Device / window / controller | Scene scale factor | Trait and bitmap scale | Captured pixels | Switch fit |
|---|---|---:|---:|---:|---:|
| Phone + pad | pad / pad / pad | 0.77 | 2 | 804 × 1748 | 63 × 28 pt |
| Phone + pad | pad / pad / phone | 0.77 | 3 | 1206 × 2622 | 63 × 28 pt |
| Phone only | phone / phone / phone | 0.77 | 2 | 804 × 1748 | 63 × 28 pt |
| Phone only | phone / phone / phone | 0.77 | 3 | 1206 × 2622 | 63 × 28 pt |

The full two-family × two-idiom × two-scale matrix gave the same switch fit and default list content margins (top 15, leading 16, bottom 15, trailing 8 pt). The screen reported 1× and each capture reported complete. In a repeat with a red 10 pt square and an on-switch, the 2× and 3× PNGs both sampled RGB (255, 0, 0) inside the square. The switch region contained 552 and 730 distinct RGB triples, respectively. The controller override affected its own traits. The family changed the underlying device and window idioms. Neither operation selected different switch dimensions in this test. These are isolated UIKit measurements. A SwiftUI toggle in a Form also has a row layout and style.

`+[_UIiOSMacIdiomManager padScaleFactor]` and `+sceneScaleFactor` both returned 0.77. Host disassembly shows `-[UIApplication _iOSMacScale]` dispatching through that manager. `-[UIApplication _useMacLayoutSpacing]` contains a separate comparison against 5, the SDK enum value for the Mac idiom. A bare Catalyst probe reported `isMacCatalystApp=1` and `isiOSAppOnMac=0`. Loupe already replaces the latter getter. `dlsym(RTLD_DEFAULT, "_UIApplicationIsiOSAppOnMac")` returned null in the linked probe. A private or inlined check may still exist. SwiftUI separately imports graph-input idioms and DesignLibrary idioms. There is no demonstrated single switch connecting these decisions. [Loupe’s process override](../../Runtime/Native.swift) · [Apple’s Catalyst idioms](https://developer.apple.com/documentation/uikit/choosing-a-user-interface-idiom-for-your-mac-app) · [Apple’s 77% scaling explanation](https://developer.apple.com/videos/play/wwdc2020/10056/)

The 0.77 presentation factor and the renderer’s pixels per point are independent here. In the source baseline Loupe pins **both** controller display scale and bitmap scale to 2. The local iPhone 17 Pro device profile specifies 1206 × 2622 at 3×. Native-sized capture is a bounded fix. Multiplying all text, row heights or screenshots by the reciprocal of 0.77 has no basis in these results. [Render host](../../Runtime/RenderHost.swift) · [Canvas presets](../../Sources/loupe/Render.swift) · [iPhone 17 Pro technical specifications](https://support.apple.com/en-us/125090)

### 3. One font hook works, and its private ABI deserves a fix

I compiled a Catalyst probe and loaded Loupe’s actual `Runtime/interpose.c` with an empty `loupe_runtime_start`. The public call was `[UIFont preferredFontForTextStyle:UIFontTextStyleBody compatibleWithTraitCollection:traits]`. The following are observed values in points.

| Body category | Hook disabled | Hook enabled | CoreText size call, platform −1 / 0 |
|---|---:|---:|---:|
| Large (default) | 17 | 17 | 17 / 17 |
| Accessibility XXXL (AX5) | 17 | 53 | 17 / 53 |

For `CTFontDescriptorCreateWithTextStyleAndAttributes` at AX5 I independently varied the two attributes. Omitting the platform key produced 17 with the target-environment key absent **and** with value 3. Setting `kCTFontTextStylePlatformAttribute` to 0 produced 53 in both cases. Explicit platform 0 was sufficient in this probe. This refines the earlier explanation of dropping `NSCTFontTargetEnvironmentAttribute`. Loupe does both operations. The corrected font’s `lineHeight` here was 62.42 at 53 pt. Upstream still measured a 62.5 pt SwiftUI frame against 64 pt in its Simulator reference. [Interposer](../../Runtime/interpose.c) · [Upstream Dynamic Type measurements](../../vendor/simless/docs/findings.md)

```sh
# In a scratch directory, set repo to the Loupe checkout.
cat > font.m <<'EOF'
#import <UIKit/UIKit.h>
int main(void) {
    @autoreleasepool {
        for (NSString *category in @[UIContentSizeCategoryLarge,
                    UIContentSizeCategoryAccessibilityExtraExtraExtraLarge]) {
            UITraitCollection *t = [UITraitCollection traitCollectionWithPreferredContentSizeCategory:category];
            UIFont *f = [UIFont preferredFontForTextStyle:UIFontTextStyleBody compatibleWithTraitCollection:t];
            printf("%s %.0f %.2f\n", category.UTF8String, f.pointSize, f.lineHeight);
        }
    }
}
EOF
printf 'void loupe_runtime_start(void) {}\n' > noop.c
sdk=$(xcrun --sdk macosx --show-sdk-path)
flock /tmp/loupe-build.lock xcrun clang -O2 -dynamiclib -target arm64-apple-ios17.0-macabi \
  -isysroot "$sdk" "$repo/Runtime/interpose.c" noop.c \
  -framework CoreText -framework CoreFoundation -o FontHook.dylib
flock /tmp/loupe-build.lock xcrun clang -target arm64-apple-ios17.0-macabi -isysroot "$sdk" \
  -F "$sdk/System/iOSSupport/System/Library/Frameworks" -fobjc-arc \
  -fmodules -fmodules-cache-path="$PWD/modules" -framework Foundation -framework UIKit font.m -o font
DYLD_INSERT_LIBRARIES="$PWD/FontHook.dylib" ./font
LOUPE_DYNAMIC_TYPE=0 DYLD_INSERT_LIBRARIES="$PWD/FontHook.dylib" ./font
xcrun dyld_info -disassemble "$C" | rg -A3 '^_CTFontDescriptorGetTextStyleSize:'
```

**Private ABI finding on 26A434.** The exported entry point sets `w5=0` and `x6=0` and branches to `TDescriptorSource::GetTextStyleSize(…, CTFontTextStylePlatform, double*, double*, bool, …)`. It preserves incoming `x3` **and** `x4`. A direct scratch call using Loupe’s four-argument declaration faulted. A corrected five-argument call with two output pointers returned `size=53, out3=0, out4=62` at AX5/platform 0. The callee also checks `GetAccessibilityMacUseDynamicTypeForCurrentApp` for selected platform values. I verified Loupe’s actual `-O2` wrapper currently tail-branches without touching `x4`, explaining how the public UIFont test can pass. Explicitly forward both output pointers after checking each supported OS. The crash was confined to the direct scratch call. The production wrapper’s correctness currently depends on register preservation outside its declared contract. [Runtime compiler flags](../../Sources/loupe/RuntimeBuild.swift)

### 4. Text and control implementations

**Text width.** I read the installed Mac `SFNS.ttf` and the runtime’s `SFUI.ttf` as font data, without registration, and shaped the upstream profile bio at 17 pt through the *same host* CoreText (`CGFontCreateWithDataProvider` → `CTFontCreateWithGraphicsFont` → `CTLineGetTypographicBounds`). Both returned **610.07422 pt**. At 17 pt the Mac face gave ascent/descent 16.4355/3.5859 and the runtime face gave 16.1865/4.1006. Their `hmtx`, `GPOS`, `GSUB`, `HVAR`, `gvar`, `fvar`, `cmap` and `trak` tables matched byte-for-byte in the inspected files. This experiment controls the shaping engine and request. Substituting the face file alone left this sample’s advance unchanged in host CoreText. The descriptor, tracking, optical size, fallback runs, TextKit and SwiftUI layout remain candidates. The upstream 2–4% measurement comes from actual rendered views. [Profile fixture](../../vendor/simless/Examples/SimlessDemo/SimlessDemo/DemoData.swift) · [Fidelity report](../../vendor/simless/docs/fidelity.md)

**Helvetica fallback.** Both regular Helvetica faces have 2048 units per em, `hhea` ascent/descent of 1577/−471, and Windows ascent/descent of 1946/461. Those give exactly 1.000 em and about 1.175 em. Host CoreText reported 11.550 + 3.450 = 15 pt at 15 pt. Loading either platform’s file as data on the Mac produced the same tested advance and line metrics. The iOS choice of Windows metrics is upstream’s observation. Registering a genuinely missing app font addresses that fixture. A global Helvetica size multiplier changes other text and does not specify which metrics to use. [Upstream fallback investigation](../../vendor/simless/docs/findings.md)

**Lists.** Objective-C runtime inspection of `_UIListMetrics` found `+sharedMetrics` and separate trait-dependent methods for cell, section, separator, accessory and shadow metrics. The cell method accepts style, list style, prominence, traits and state and returns a nested structure. The section method also accepts list geometry and spacing style. The UIKitCore strings include `_UIListMetrics+Extensions.swift` and the invalid-idiom diagnostic seen in upstream crashes. This identifies a concrete place to inspect a failing list. The contribution of those returned metrics to the observed 2 pt error remains unmeasured.

**Stepper.** The disassembly of Catalyst `DefaultStepperStyle.makeBody` references the following demangled type. The matching branch installs the segmented style for a Catalyst idiom predicate. Upstream traced 1,819 consecutive default-style lookups with a phone override. Its pad run selected `SegmentedButtonStepperStyle` followed by `UIKitStepper`. Together these local and upstream observations support a missing effective style for the forced phone context. Loupe already preflights a fixture for the stepper’s increment/decrement controls and falls back. [Upstream trace](../../vendor/simless/docs/findings.md) · [Loupe preflight](../../Sources/loupe/Render.swift)

```text
SwiftUI.StaticIf<SwiftUI.InterfaceIdiomPredicate<SwiftUI.MacCatalystInterfaceIdiom>,
                 SwiftUI.StepperStyleModifier<SwiftUI.SegmentedButtonStepperStyle>,
                 SwiftUI.EmptyModifier>
```

```sh
xcrun dyld_info -function_starts "$U" | rg 'MacLayoutSpacing|iOSMacScale|ListMetricsTemporaryConstants'
xcrun dyld_info -section __TEXT __cstring "$U" | rg '_UIListMetrics|unknown user interface idiom'
xcrun dyld_info -imports "$S" | rg 'defaultInterfaceIdiom|InterfaceIdiomV11macCatalyst|DesignIdiom'
xcrun dyld_info -disassemble "$S" | rg 'MacCatalysteF0VGAA20StepperStyleModifier' | head -1 | xcrun swift-demangle
```

### 5. What the archived screenshots demonstrate

The pinned simless report labels 8 of 14 light/dark renders a match using **accessibility geometry with tolerance**, including minor width differences. I also compared the already-published 402 × 874 RGB images in the rectangle `(0,80)–(402,780)`. The Welcome pair differed at **21,017 of 281,400 pixels**. The Login pair differed at **33,250**. Both pass upstream’s accessibility comparison. In a separate iOS 26.5 comparison, the phone override raised the match count from 10/17 to 11/17. The split-view navigation bar improved while pills, toggle rows and text still differed. The assets were resized for publication. These counts describe the stored images only. They cannot estimate the current Loupe error rate or a hardware mismatch percentage. [Archived report and pairs](../../vendor/simless/docs/fidelity/report.md) · [How the PNGs were resized](../../vendor/simless/docs/fidelity.md)

```python
from pathlib import Path
from PIL import Image
folder = Path("vendor/simless/docs/fidelity")
for screen in ("Welcome", "Login"):
    images = [Image.open(folder / f"{screen}-light-{backend}.png").convert("RGB")
              .crop((0, 80, 402, 780)) for backend in ("simulator", "simless")]
    a, b = [image.tobytes() for image in images]
    print(screen, sum(a[i:i+3] != b[i:i+3] for i in range(0, len(a), 3)))
```

## Gap-by-gap decision

Confidence describes the specific correction or attribution. Upstream numbers refer to its fixtures and OS versions.

| Gap | Mechanism and evidence | Proposed treatment | Confidence |
|---|---|---|---|
| Bitmap size and point rounding | Both scales hardcoded to 2 in baseline. Native 3× dimensions reproduced locally. A host screen can still report 1×. | Carry scale in the device preset to the window/controller traits and bitmap. Verify asset selection, layer `contentsScale` and fractional-point boundaries separately. | High for pixel dimensions |
| Device vs. view idiom, nav bars, sheets | Family controls process idiom. Controller override leaves ancestors unchanged. Upstream observed a sheet hierarchy exception and a list trap at unspecified idiom. | Preserve Loupe’s window/parent safeguards. Compare coherent phone-only fixtures in isolation. Surface the effective device/window/controller values. | High for individual trait branches |
| Dynamic Type | Direct A/B above. AX5 body 17 → 53. Height still differs upstream. | Preserve the table selection, correct the private ABI, test multiple styles, accessibility sizes and OS builds. | High for tested point sizes |
| Text 2–4% wider, occasional rewrap | Upstream’s profile bio takes a third line. Matched font tables and same-engine sample narrow the candidates. | Compare attributed glyph runs, advances, optical-size/weight/feature attributes and constrained line breaks on a paired iPhone fixture. | Root cause open |
| Missing custom font, Helvetica height | App registration and selection of vertical metrics. Both table totals verified locally. | Check built `UIAppFonts` and resolved PostScript names. Fix registration in apps that intend a custom font. | High for that fallback |
| TextKit sizing | Upstream measured chat bubbles 25–31 pt wider in one app. Its separate text-fitting probe even returned the proposed width for “Hi”. Phone idiom did not fix the bubble. | Match the same `UITextView` configuration, container inset, padding, TextKit generation and width proposal on device. Correct a specific demonstrated cause. | Low for a general interceptor |
| List cells 72 vs. 70 pt | Trait-sensitive UIKit metrics and SwiftUI self-sizing both participate. Default public margins stayed constant in the local idiom test. | Measure fitted content, separators, section spacing and final cell frame independently by style and text size. | Medium for a fixture, low for global −2 |
| Form toggle rows 58 vs. 52 pt, pill/toolbar metrics | Different control providers exist. The tested Mac switch stayed 63 × 28 pt under all eight combinations. Upstream measured 36 vs. 22 pt bar buttons. | Compare intrinsic control size, title, content margins and minimum row height independently. Keep fixes local to a verified provider/style. | Medium for a fixture, low for global −6 |
| Stepper on phone | Compiled Catalyst style predicate plus upstream repeated default-style resolution. | Keep preflight/fallback and report the actual idiom. Check each OS build before relaxing it. | High for diagnosis, low for generic interposition |
| Menus, compact date pickers, alerts, accent | `UINSMenuController` resolves to host `UIKitMacHelper`. Upstream observed AppKit menu tracking and text-field-style compact pickers. Loupe constructs action/AX rows for these interactions and already applies active appearance, window tint and a switch tint. | Test actions and visible presentation separately. Compare explicit app tints and system accents with a reference. Use the iPhone for transient system UI pixels. | High for backend difference, low for identical presentation |
| External layers, images, effects, system chrome | The fixture capture draws the hosted view. A scene, system windows, keyboard, WebKit/Metal surfaces, image decoder, color space and compositor can affect the final frame. The snapshot API can explicitly report missing image data. | Record snapshot success and capture scope. Validate P3/alpha, GPU content and system-owned UI with whole-display device screenshots. | High for capture boundary, scene-specific for pixels |

Sources for the paired screen values and the interaction implementations are the [upstream measurements](../../vendor/simless/docs/fidelity.md), [additional upstream findings](../../vendor/simless/docs/findings.md), [Loupe menus](../../Runtime/Menus.swift), [date pickers](../../Runtime/DatePickers.swift), [alerts](../../Runtime/NativeAlerts.swift), and [Apple’s snapshot return contract](https://developer.apple.com/documentation/uikit/uiview/drawhierarchy%28in%3Aafterscreenupdates%3A%29).

## Using the real iOS frameworks without booting a Simulator

**An installed Simulator runtime is distinct from a booted Simulator.** SimRun launches a Simulator-platform app against `dyld_sim` and that runtime’s UIKit, SwiftUI, CoreText and QuartzCore. It supplies a bootstrap namespace, FrontBoard scene host, in-process Core Animation server/framebuffer, IOSurface and Metal host services. Headless mode still produces frames. This solves a much larger part of the UI-implementation mismatch. The app’s graphics ultimately run on the Mac GPU. The pinned scene code sets light appearance explicitly. A runtime-matched frame remains a different reference from a screenshot of a physical phone. [Architecture](../../vendor/SimRun/docs/architecture.md) · [Renderer and first-frame dependencies](../../vendor/SimRun/docs/render.md) · [Scene construction](../../vendor/SimRun/src/sim/shims/app/scenes/scenes.m) · [Apple’s GPU distinction](https://developer.apple.com/documentation/metal/developing-metal-apps-that-run-in-simulator)

**SIP status of this route.** The project states SIP-off as a requirement and records development with SIP disabled. I verified on disk that `dyld_sim` and `com.apple.MTLCompilerService` in the installed image are Apple-signed Simulator-platform executables. SimRun’s first-draw account identifies a shader-compiler dependency. Its service launcher supplies its own library to the service. The vendor also describes an unavailable software CA renderer in that runtime and a cold-cache failure if the compiler service cannot be reached. These are additional dependencies beyond running code in an app the developer owns. Apple documents different launch rules for protected processes. Code-signature metadata alone does not establish the first failing instruction or service on a stock Mac. I did not launch these helpers or test a modified SimRun. Apple’s published dyld selects the Simulator loader for a Simulator-platform main executable. Setting a runtime search root on a Catalyst app does not select it. A future narrower renderer remains unproven. [Apple’s loader source](https://github.com/apple-oss-distributions/dyld/blob/main/dyld/dyldMain.cpp) · [SimRun requirements](../../vendor/SimRun/README.md) · [Research log](../../vendor/SimRun/docs/research-log.md) · [Service launcher](../../vendor/SimRun/src/sim/shims/xpcservices/xpcservices.m) · [Apple’s runtime protections](https://developer.apple.com/library/archive/documentation/Security/Conceptual/System_Integrity_Protection_Guide/RuntimeProtections/RuntimeProtections.html)

If “without the Simulator” also excludes its runtime files, this avenue lacks the framework binaries altogether. Apple’s Designed for iPhone/iPad mode on the Mac uses Catalyst infrastructure and maps system behaviors to macOS. A SwiftUI `ImageRenderer` covers primitives, with placeholders for views such as web or media content. Neither offers a general rendering backend for existing iOS apps. A Mac that requests a screenshot from a paired iPhone can remain headless and use no Simulator. The iPhone is then the renderer. [Apple on iOS apps running on macOS](https://developer.apple.com/documentation/apple-silicon/adapting-ios-code-to-run-in-the-macos-environment) · [Apple’s ImageRenderer coverage](https://developer.apple.com/documentation/swiftui/imagerenderer) · [Loupe’s headless renderer study](../sources/headless-render.md)

## Recommended work, effort and risks

Estimates are for one engineer familiar with Loupe, with access to a target iPhone for reference capture.

1. **1–2 days.** Carry device scale end to end. Record actual traits, backing pixel dimensions and the `drawHierarchy` return value. Audit the CoreText ABI across supported host builds and regression-test large/AX5 with the hook enabled and disabled.
2. **3–5 days.** Create repeatable iPhone goldens for the same build, device model, iOS build, locale, appearance, Dynamic Type, font registration, data and animation state. Include text at a wrap threshold, a multi-row list, a toggle Form, a Stepper, a menu and a scene-backed effect. Compare native-resolution decoded pixels in a common color space, line breaks and AX frames separately. Record capture boundary and intentional masks. Existing downsized PNGs are suitable for triage.
3. **1–2 weeks, time-boxed.** Trace one failing text fixture and one row fixture on both hosts. Accept a scoped correction only if it improves the paired screen and holds across weights, sizes, styles and a second OS build. Version private hooks and retain a way to turn each off. Prefer a measured per-fixture limitation over a global size or tracking factor.
4. **For an exactness requirement**, budget roughly **2–5 days** to integrate an already provisioned iPhone capture into an existing fixture harness. Actual signing, fixture launchability and device availability control that estimate. Keep captures for offline comparisons on the Mac. A separate no-boot runtime prototype would merit at most a **1–2 week feasibility study** under the unchanged SIP policy before funding a backend. There is no defensible estimate for full compatibility across releases. Stop unless it produces a cold first frame with representative text, controls and a composited effect through supported permissions. A maintained general implementation would be a multi-month commitment with recurring OS-specific work and no demonstrated route to hardware pixel identity.

The largest maintenance risks are private C ABI changes, SwiftUI styles compiled into specialized generic code, independent app/framework SDK availability decisions, and OS-specific system services. A passing tree can hide color, text or compositor differences. A native-size PNG can encode a perfectly complete snapshot of the wrong platform’s controls. Device-reference claims should name the fixture, capture scope, device and OS build.
