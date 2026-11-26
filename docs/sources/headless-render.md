# Headless rendering sources: swiftui-render and SimRun

Studied for loupe's render host. Both are git submodules, read-only:

| Source | Path | Commit read | License |
|---|---|---|---|
| swiftui-render (olliewagner) | `vendor/swiftui-render` | `0125409` (2026-03-16) | MIT |
| SimRun (unixzii / Cyandev) | `vendor/SimRun` | `f8557b3` (2026-11-16) | MIT |

This note comes from reading the source only. Nothing was built or run. Claims marked **(inferred)** are my reading of
the code and were not observed at runtime. **(vendor claim)** means the project's docs say it and I did not check it.
Line references are to the commits above.

---

## Summary

- **swiftui-render** is a small Swift CLI (about 2.2 kLOC). It compiles a single `.swift` file that defines
  `struct Preview: View` together with a generated host template, then runs the result and writes a PNG. It has three
  backends:
  - **default**: AppKit `ImageRenderer`. This is macOS SwiftUI, not iOS.
  - **apphost**: an offscreen `NSWindow` with `NSHostingView`, also macOS.
  - **catalyst**: compiled with `-target arm64-apple-ios17.0-macabi` against the macOS SDK's `iOSSupport` frameworks.
    It is launched as a hand-made `.app` through `open`, renders with `UIHostingController` and
    `drawHierarchy(in:afterScreenUpdates:)` into a `UIGraphicsImageRenderer`.

  The **daemon** is a long-lived Catalyst app. On each request it `dlopen`s a freshly compiled view dylib. It is faster
  because it skips launching and bootstrapping an app every time. It does not skip compiling.

  The "iPhone" presets set only a point size. The idiom stays the Catalyst one (`.pad`, **(inferred)**), the hosting
  view is never put in a window (so the safe area is zero), and the device frame is a decoration drawn over the
  finished picture.
- **SimRun** is a large Objective-C/C research project (about 30 kLOC). It runs **unmodified iOS-Simulator `.app` builds
  as plain macOS processes**. It does not boot a simulator, does not use `launchd_sim`, and has no backboardd and no
  SpringBoard.
  - There is no Mach-O rewriting for Simulator builds. The kernel and dyld already run `IOSSIMULATOR`-platform binaries
    on macOS: SimRun sets `DYLD_ROOT_PATH` to the runtime root, so dyld loads `dyld_sim` and the runtime's own UIKit,
    SwiftUI, QuartzCore and CoreText. Device builds, on the other hand, are retagged from `IOS` to `IOSSIMULATOR`.
  - SimRun replaces the missing system services:
    - `simns`, a `launchd_sim` stand-in that speaks sim libxpc's pipe protocol;
    - an in-process CoreAnimation render server (`CAWindowServer`) drawing to a fake `SimFramebuffer`;
    - an in-process FrontBoard scene host;
    - host-side IOSurface and Metal "sim2host" XPC services;
    - `DYLD_INSERT_LIBRARIES` shims.
  - Fidelity is effectively the Simulator's: the device type, MobileGestalt capabilities, safe areas and Dynamic
    Island are real. About 0.6 s to first frame is a vendor claim.
  - It **needs SIP turned off**, Apple silicon, an installed iOS Simulator runtime, and apps that use the UIScene
    lifecycle. It depends heavily on private SPI that changes between runtime versions.
- **For loupe:** the default render host should be a **Catalyst-class in-process host**: either compile the app for
  macabi, or retag the iOS binary as Mac Catalyst the way `vendor/simless` does. Use a persistent daemon and
  `dlopen`ed preview dylibs in the style of swiftui-render, with corrected traits, safe areas and windowing. A
  **SimRun-style simulator-runtime-on-Mac backend** should be an **opt-in high-fidelity mode**, used only when SIP is
  off. The **real Simulator** is the fallback that always works and the reference for calibration. This Mac reports
  `System Integrity Protection status: enabled` (checked with `csrutil status`), so SimRun cannot run here as it is.

---

## swiftui-render

### Architecture

```
swiftui-render (SwiftPM CLI, ArgumentParser)                     Sources/SwiftUIRender/
 ├─ RenderOptions → RenderConfig                                 Options.swift, RenderConfig.swift
 ├─ TemplateGenerator: host source per backend                   Templates/TemplateGenerator.swift
 ├─ SwiftCompiler: xcrun swiftc (exe or dylib)                   Compilation/SwiftCompiler.swift
 ├─ CompileAndRender: one-shot compile → run → PNG, binary cache Renderers/CompileAndRender.swift
 └─ DaemonClient: dylib compile + file-trigger IPC               Renderers/DaemonClient.swift
        │
        ▼
SwiftUIRenderDaemon.app (Mac Catalyst, LSUIElement)              Daemon/daemon.swift
   polls /tmp/swiftui-render-daemon every 100 ms → dlopen → render → PNG
```

### Step by step: the one-shot Catalyst backend (`--backend catalyst`; `inspect` forces it)

1. **Options** (`Options.swift`). The defaults are `scale = 2` and `-o /tmp/swiftui-render.png`. The presets give
   points only:
   - `--iphone` 390×844
   - `--iphone-se` 375×667
   - `--iphone-pro-max` 430×932
   - `--ipad` 1024×1366
   - widgets 170×170, 364×170 and 364×382

   With no size, `RenderConfig.resolvedWidth/Height` fall back to 390×844. A regex checks that the input file contains
   `struct Preview … View`.
2. **Cache key** (`RenderConfig.swift:22`). It is SHA-256 of the file content plus backend, width, height, scale,
   dark, annotate, deviceFrame and outputPath, cut to 16 hex characters. Anything the file imports is **not** part of
   the key, but single-file input means there is nothing else to import. Cached builds live in
   `~/.cache/swiftui-render/<key>.app`.
3. **App bundle** (`CompileAndRender.swift:37-62`). It is written by hand: `Renderer.app/Contents/MacOS/renderer`
   plus an `Info.plist` holding only `CFBundleIdentifier=com.swiftui-render.catalyst`, `CFBundleExecutable`,
   `CFBundlePackageType=APPL` and `LSUIElement=true`. There is **no `UIDeviceFamily`**, no signing step and no
   entitlements. The linker's ad-hoc signature on arm64 is enough **(inferred)**.
4. **Template** (`TemplateGenerator.swift:catalystTemplate`). It contains:
   - `@main` → `UIApplicationMain`, an app delegate and a scene delegate class;
   - a `render()` call scheduled with `DispatchQueue.main.asyncAfter(0.5 s)` from
     `didFinishLaunchingWithOptions`;
   - `render()` itself:
     - `UIHostingController(rootView: Preview())`, then `hc.view.frame = (0,0,w,h)`;
     - `overrideUserInterfaceStyle = .dark` or `.unspecified` (so light mode means "whatever the Mac is set to"
       **(inferred)**), and `backgroundColor = .systemBackground`;
     - ten passes of `RunLoop.run(until: +50 ms)` plus `setNeedsLayout`/`layoutIfNeeded`, a fixed wait of about
       0.5 s;
     - a `UIGraphicsImageRenderer` (format.scale = `scale`) calling
       `hc.view.drawHierarchy(in:afterScreenUpdates: true)`;
     - optional annotation, layer-tree dump and device frame, then `pngData()` written to disk, then `exit(0)`.
   - **The hosting controller is never added to a `UIWindow`.** The scene delegate declares `var window` but never
     creates one. So `safeAreaInsets` is zero, and the trait collection comes from the controller with no window or
     scene above it **(inferred)**.
5. **Compile** (`SwiftCompiler.compile`, Catalyst branch):

   ```
   xcrun swiftc -swift-version 5 -suppress-warnings -Onone -parse-as-library \
     -target arm64-apple-ios17.0-macabi \
     -sdk "$(xcrun --show-sdk-path)" \                # the macOS SDK
     -Fsystem "$SDK/System/iOSSupport/System/Library/Frameworks" \
     -framework SwiftUI -framework UIKit \
     <user.swift> <renderer.swift> -o Renderer.app/Contents/MacOS/renderer
   ```

   The deployment target is fixed at iOS 17.0 (macabi) and there is no `-j` or incremental build. On failure only the
   lines containing `error:` are kept, with their paths cut down to file names.
6. **Run** (`CompileAndRender.swift:75-80`). `open -W -g Renderer.app` goes through LaunchServices, because a
   Catalyst UIKit app needs a bundle and LaunchServices registration. The renderer's stdout does not reach the CLI,
   so the template writes its result line to a temporary `output-info.txt`. The layer tree goes to
   `/tmp/swiftui-render-tree.txt`. **There is no timeout:** a view that hangs blocks `open -W` forever.

### The macOS backends (default and `apphost`)

- **default**: `ImageRenderer(content: Preview().frame(...).background(...).environment(\.colorScheme))` →
  `nsImage` → PNG. It is compiled with plain `-framework SwiftUI -framework AppKit`, which means **macOS SwiftUI**: Mac
  controls, Mac fonts and Mac metrics. `Options.swift:118` warns that `NavigationStack`, `List`, `ScrollView`,
  `TabView` and `Form` come out blank. It is useless for iOS fidelity.
- **apphost**: a borderless `NSWindow` at (-9999,-9999) with `NSHostingView`, ten 50 ms run-loop spins, then
  `displayIgnoringOpacity` into an `NSBitmapImageRep`. Still macOS SwiftUI.

### Daemon mode (`--daemon`; `snapshot` and `preview` always use it)

- **Host.** `Daemon/daemon.swift` is built by `swiftui-render daemon build` with the same macabi flags into
  `~/.local/share/swiftui-render/SwiftUIRenderDaemon.app` (LSUIElement). `install.sh` copies the source there first.
  The app makes a real `UIWindow` in its scene with an empty root view controller and starts a 100 ms `Timer` that
  checks for a trigger file.
- **Client** (`DaemonClient.render`):
  1. Start the daemon if needed (`open -g`, then wait up to 5 s for `daemon.pid`). It is considered alive when
     `kill(pid,0) == 0`.
  2. Compile a dylib with `swiftc -emit-library … -module-name PreviewModule <user.swift> bridge.swift -o
     /tmp/swiftui-render-daemon/preview.dylib`. The bridge is:

     ```swift
     @_cdecl("_createHostingController")
     public func _createHostingController() -> UnsafeMutableRawPointer {
         Unmanaged.passRetained(UIHostingController(rootView: AnyView(Preview()))).toOpaque()
     }
     ```

  3. Write `request.json`: `{width,height,scale,dark,output,annotate,deviceFrame,tree,snapshot}`. It is built by
     string interpolation with **no JSON escaping** of `output`.
  4. Touch `reload.trigger`, then poll `reload.done` every 100 ms for up to 10 s. A result starting with `ERROR` is a
     failure.
- **Daemon** (`HotReloadManager.reload`):
  1. `dlclose` the previous handle.
  2. Copy `preview.dylib` to `preview_<n>.dylib`, because dyld caches images by path, and delete the copy from two
     loads ago.
  3. `dlopen(RTLD_NOW)`, then `dlsym("_createHostingController")`, then `takeRetainedValue()`.
  4. Lay out and render exactly as the one-shot template does. The new controller is **again not attached to the
     window**: `window.rootViewController` stays the empty one.
  5. Optionally:
     - a layer-tree dump that guesses kinds from layer class names (`CGDrawingLayer` → Text, `ImageLayer` → Image);
     - an accessibility walk (`isAccessibilityElement`, `accessibilityLabel/Traits/Value/Frame`) giving `@eN` refs;
     - annotations and the device frame.
  6. Write the PNG and a `done` line with load and total milliseconds.
- **Why it is faster.** It skips building and copying the app bundle, the LaunchServices `open`, the
  `UIApplicationMain`/Catalyst/AppKit bootstrap and the 0.5 s `asyncAfter`. **It does not skip compiling:** every
  render still runs `swiftc` on the view, and the daemon path never uses the binary cache. The README's "~5x faster"
  is a vendor claim, and the repo has no benchmark.
- **Hazards (inferred):**
  - Swift and ObjC images generally cannot really be unloaded by `dlclose`, so each reload leaks the old image, which
    grows memory over a long session.
  - Every reload defines `PreviewModule.Preview` again (it has no ObjC class, so there is no runtime clash, but
    anything `@objc` would clash).
  - One global `/tmp/swiftui-render-daemon` means **no concurrency**: two agents overwrite each other's
    `preview.dylib` and trigger files.
  - Polling adds up to 100 ms of latency on each side.
  - `Snapshot.swift` says it "needs real UIWindow for accessibility", but the controller is not in a window, so
    `accessibilityFrame` values are not reliable screen coordinates.

### Key techniques worth noting

- **macabi compile against the macOS SDK** with `-Fsystem $SDK/System/iOSSupport/System/Library/Frameworks`. iOS
  SwiftUI and UIKit are available without an iOS SDK slice or a simulator.
- **A persistent UIKit host process plus `dlopen` of each edit** under a unique path. This is the core trick for
  speed.
- **`@_cdecl` factory returning a retained `UIViewController`** as an ABI boundary that does not depend on Swift
  mangling.
- **`drawHierarchy(afterScreenUpdates: true)` into `UIGraphicsImageRenderer`**, with an explicit `format.scale`, so the
  output pixel scale does not depend on the Mac's display.
- **Turning layers and accessibility into text** (`inspect`, `snapshot`) gives an agent structure next to the pixels.
- **Faked device chrome** (`__addDeviceFrame`): a 55 pt corner clip, a Dynamic Island pill at y=11 (126×37.33), a
  "9:41" clock and SF Symbols for cellular, Wi-Fi and battery, a home indicator. It is drawn over the finished picture
  and does **not** inset the content.

---

## SimRun

### Architecture

```
simrun (CLI, Foundation only)  ── unix socket (include/simrund_proto.h) ──▶  SimRun.app = simrund (AppKit)
  argv, env, stdio fds                                                         │ one SRSession per app (window or headless)
                                                                               │ sim2host XPC services (gpuhost, pasteboard,
                                                                               │   docpicker, privacy, motion, camera, audiohald)
                                                                               ├─ simns --serve  (launchd_sim stand-in, per runtime)
                                                                               │    └─ real sim daemons on demand: notifyd, cfprefsd,
                                                                               │       trustd, securityd, containermanagerd, nsurlsessiond, …
                                                                               └─ app (sim binary), bootstrap port = its simns namespace,
                                                                                  DYLD_INSERT_LIBRARIES = xpcservices.dylib:app.dylib,
                                                                                  SIMULATOR_FRAMEBUFFER_FRAMEWORK = SimRun's fake SimFramebuffer
```

`docs/architecture.md` is the authoritative overview, and `docs/research-log.md` is the record of the investigation.
The research log says plainly that "Mac Catalyst retagging (Approach A) works but is NOT the goal here" (fact 6).

### Step by step: how a Simulator binary runs on macOS

1. **Accepting the app** (`architecture.md`, `apps/library.m`). The app needs a top-level `Info.plist` with a
   `CFBundleExecutable` whose arm64 slice is `IOSSIMULATOR`, or `IOS` and not encrypted (a device build).
2. **Device builds only: retagging** (`src/host/simrund/apps/devicebuild.m`). The app is APFS-cloned into
   `~/Library/Caches/dev.simrun.SimRun/DeviceBuilds/`. Then:
   - Mach-Os are thinned to arm64, and `LC_BUILD_VERSION.platform` is rewritten from `PLATFORM_IOS` to
     `PLATFORM_IOSSIMULATOR`. An old `LC_VERSION_MIN_IPHONEOS` becomes an `LC_BUILD_VERSION`.
   - `__RESTRICT` segments are renamed, because dyld would otherwise ignore `DYLD_INSERT_LIBRARIES`.
   - The Info.plist platform keys are changed to the simulator's.
   - Everything is re-signed ad hoc from the deepest bundle up, and entitlements are lost.

   This takes about 0.3 s for an 85 MB app (vendor claim). **Simulator builds are not modified.**
3. **Choosing runtime and device** (`device/environment.m`):
   - **Runtime.** Runtimes are found with `xcrun simctl list runtimes`, falling back to scanning
     `/Library/Developer/CoreSimulator/Volumes`, cryptexd mounts and `Profiles/Runtimes`.
   - **Device type.** It comes from a `.simdevicetype` bundle. Its `capabilities.plist` supplies `idiom`,
     `ScreenDimensionsCapability` (`main-screen-width/height/scale/pitch`) and `DeviceCornerRadius`. `profile.plist`
     supplies `modelIdentifier`, `productClass` and extra environment.
   - The default device is the newest iPhone with a 1206×2622 screen, a 6.3-inch Pro at 402×874 pt @3x.
4. **Environment** (`environment.m:452-590`). SimRun builds the variables `launchd_sim` would set:
   - `DYLD_ROOT_PATH`, `SIMULATOR_ROOT` and `IPHONE_SIMULATOR_ROOT` = R, the runtime root;
   - `DYLD_SHARED_CACHE_DIR=$R/System/Library/Caches/com.apple.dyld`, plus fallback framework and library paths;
   - `SIMULATOR_CAPABILITIES` (MobileGestalt answers from it), `SIMULATOR_MODEL_IDENTIFIER`,
     `SIMULATOR_PRODUCT_CLASS` and `SIMULATOR_MAINSCREEN_{WIDTH,HEIGHT,SCALE,PITCH}`;
   - `SIMULATOR_UDID` set to an all-zero UUID;
   - `HOME`, `CFFIXED_USER_HOME` and `TMPDIR` = the app's data container;
   - `XPC_FLAGS=0x0`, which is required, or sim libxpc falls into null-bootstrap mode (`docs/simns.md`).

   The macOS kernel and dyld see an `IOSSIMULATOR` binary, load `$DYLD_ROOT_PATH/usr/lib/dyld_sim`, and from then on
   every framework is the **runtime's**: UIKit, SwiftUI, QuartzCore, CoreText, fonts (`research-log.md` fact 1).
5. **simns, the launchd_sim stand-in** (`src/sim/simns/simns.c`, `docs/simns.md`):
   - It speaks sim libxpc's XPC-pipe routines: 204 register, 206 check-in, 207 look-up, 804/805 mach-service
     connect/listen, 403/406 event publisher.
   - It keeps a private namespace per app, layered over a shared global one.
   - It starts allow-listed real sim daemons from `$R/System/Library/LaunchDaemons/*.plist` the first time someone
     looks them up, and starts them again after they die by holding the port-destroyed receive rights.
   - simrund registers its sim2host listeners in each simns.
6. **Spawning** (`session/session.m:433-470`):
   - The app is started with `posix_spawn`, with `posix_spawnattr_setspecialport_np(…, TASK_BOOTSTRAP_PORT)` set to
     the app's simns namespace and `POSIX_SPAWN_CLOEXEC_DEFAULT`.
   - The client's stdio is passed through with `dup2`.
   - The session's Mach port reaches the child through `mach_ports_register` (`mach_ports_lookup()[0]` in the child),
     so spawns are serialized on the main thread.
   - `DYLD_INSERT_LIBRARIES=xpcservices.dylib:app.dylib`, plus `--insert <dylib>` if given.
7. **app.dylib modules** start in order (`src/sim/shims/app/app.m`):
   - **render** (`render/render.m`, `docs/render.md`) calls `[CAWindowServer serverWithOptions:@{}]` in-process, as
     backboardd would. QuartzCore `dlopen`s `$SIMULATOR_FRAMEBUFFER_FRAMEWORK`, which is SimRun's fake
     `SimFramebuffer` (`src/sim/simfb/simfb.m`). The fake exports all 58 `SFB*` symbols and reports one display
     named "LCD" (UID "PurpleMain") at the device's pixel size. The sim render server has no software path, so:
     - Metal goes through host `MTLSimImplementation`;
     - IOSurfaces go through host `IOSurfaceRemoteServer`. Both are anonymous XPC listeners flagged with
       `xpc_connection_enable_sim2host_4sim`, which accepts the `!CPX` wire magic (`sim2host/gpuhost.m`).
     - Shader compiles go to the sim `MTLCompilerService`, which xpcservices.dylib spawns, with an `xpc_main`
       replacement and serialized peers.

     Each present is GPU-blitted into one of four display buffers that SimRun owns, and an `SR_MSG_FRAME` with an ack
     protocol prevents tearing.
   - **scenes** (`scenes/scenes.m`, `docs/scenes.md`) interposes `BKSDisplayServicesStart` (it calls
     `GSSetMainScreenInfo` and turns the backlight notify state on) and `FBSWorkspaceInitialize`. It builds a
     `FBSWorkspaceScenesClient` **by hand**, with `class_createInstance` and ivars, because its initializers are
     `objc_direct`. Then it calls `createSceneWithIdentity:parameters:transitionContext:completion:` with
     `UIApplicationSceneSpecification` settings:
     - frame, orientation and foreground;
     - **`userInterfaceStyle` = Light, hard-coded** at `scenes.m:312`;
     - `statusBarHeight`;
     - **safe-area insets for each orientation from `UISApplicationSupportDisplayEdgeInfo.defaultDisplayEdgeInfo`**,
       that is, MobileGestalt reading the device type's capabilities. The fallbacks are 62/34 for notched phones,
       20/0 for home-button phones and 24/20 for iPads.

     It also swizzles a fake HID-services endpoint and makes `UTType conformsToType:nil` return NO. Resize, rotation
     and foreground changes go through `FBSSceneSettingsDiff`.
   - The other modules: **hid** (IOHIDEvents into `-[UIApplication _enqueueHIDEvent:]`, trackpad gestures as real
     touches), **textinput**, **pboard**, **drag**, **docpicker**, **keychain** (plaintext plist), **webkit**
     (spawns the WebContent, Networking and GPU helpers), **mps**, **script** (JavaScriptCore `simrun eval` with a
     Playwright-like accessibility API, plus a layer-tree stream for `inspect`), **tcc**, **audio**, **camera**,
     **motion**, **locale**, **container**.
8. **Host display and screenshot** (`session/session.m`). A windowed session sets the presented IOSurface as the
   `contents` of a layer, with implicit animations off. `simrun screenshot` (`-screenshotPNG`, `session.m:791`) locks
   the last presented BGRA IOSurface, copies it into a CGImage, cropped to the content size, and encodes a PNG.
   Pixels are therefore the device's (for example 1206×2622).

### Headless mode and isolation (`architecture.md` "Headless apps", `sim2host/pasteboardhost.m`)

- `simrun run --headless` (or `SIMRUN_HEADLESS=1`): the session never shows or activates a window, and frames are not
  put on the window layer. The app still renders at the display's refresh rate, so `screenshot`, `eval` and `inspect`
  work. Input from `eval` goes into the app through accessibility and HID, never through the Mac's mouse or keyboard.
- When `simrun` starts SimRun (`--serve`), it is an accessory app with no Dock icon until something needs a window. It
  quits after 10 idle minutes (`SIMRUND_IDLE`).
- **Own clipboard:** a headless app's general and named UIPasteboards are private Mac pasteboards,
  `dev.simrun.pboard.<pid>.<name>`, released when the app exits (`pasteboardhost.m:126`). Windowed apps share the
  Mac's general pasteboard.
- Document pickers wait for `simrun pick` or use `--pick` paths up front. `--mute` silences the app; `--mic` and
  `--camera` feed in files.
- **Profiles** (`-p`) give each instance its own data container. The keychain and app-group containers stay shared.
- **Not isolation:** apps are **not sandboxed** and run as the user with full file access. The keychain is plaintext.

### What works (vendor claims, `README.md` and `docs/reference.md` "Known gaps")

**Works:**
- UIKit, SwiftUI and Liquid Glass, with the iPhone's own controls;
- networking, including TLS through sim trustd;
- `WKWebView`, but with unsandboxed helpers;
- Metal and MPSGraph;
- CoreMotion from the MacBook's sensors;
- AVFoundation capture from the Mac's camera or a file;
- recording from the Mac's microphone, from what the Mac plays, or from a file;
- the keychain, but faked;
- document pickers through the Mac's open and save panels;
- background URLSession through nsurlsessiond;
- watchOS apps and WatchConnectivity pairing;
- locale and region taken from the Mac.

**Missing or broken:**
- apps without UIScene;
- an on-screen keyboard (keys are US-positional, and the first focus of a text field stalls for 2–3 s);
- rotation in the viewer, and `deviceOrientation` is not wired;
- RunningBoard, so apps are never suspended;
- LaunchServices, so UTType knows only the core types;
- `SFSafariViewController` and `ASWebAuthenticationSession`;
- `UIPasteControl`;
- drag and drop between apps;
- termination code (SIGTERM, then SIGKILL after 1.5 s);
- extensions and embedded frameworks are untested.

**No appearance or Dynamic Type switch:** the scene style is hard-coded to light, and I found no environment variable
or CLI flag for dark mode or content size. You could add them through `SRScenesUpdate` or an `--insert` dylib
**(inferred)**.

### How SimRun differs from Catalyst

|  | SimRun | Mac Catalyst (compiled or retagged) |
|---|---|---|
| Binary platform | `IOSSIMULATOR` (7), unchanged | `MACCATALYST` (6) |
| Frameworks loaded | the **simulator runtime's** iOS UIKit, SwiftUI, QuartzCore and CoreText via `dyld_sim` | the **macOS** zippered UIKitCore and SwiftUI (iOSSupport), adapting iOS APIs to AppKit |
| System services | reimplemented: simns, in-process CA server, FrontBoard, BackBoard stubs, sim daemons | the real macOS ones: WindowServer, LaunchServices, AppKit as the scene host |
| Rendering | sim CA server → Metal over sim2host → IOSurface → PNG | macOS CA/WindowServer; offscreen `drawHierarchy` or layer render |
| Device identity | MobileGestalt from `capabilities.plist`, so `UIDevice` reports the real model and idiom | `UIDevice` is the Mac's: `.pad`, or `.mac` with Mac idiom |
| Launch | `posix_spawn` with no LaunchServices, so many instances can run | an `.app` bundle through LaunchServices; one instance per bundle id (simless findings) |

---

## Comparison table: SimRun-style simulator runtime vs Mac Catalyst retagging

"Catalyst retag" here covers both swiftui-render's approach (compiled for macabi) and simless's approach (iOS binary
retagged from platform 2 to 6). The facts about retagging come from `vendor/simless/docs/findings.md`, quoted where
they are relevant.

| Dimension | SimRun (sim runtime on the Mac) | Catalyst retag / macabi compile | swiftui-render as shipped (catalyst backend) |
|---|---|---|---|
| **Idiom** | real `.phone` or `.pad` from the device type | `.pad` by default (`.phone` only for iPhone-only apps per simless); `traitOverrides.userInterfaceIdiom = .phone` crashes SwiftUI `Stepper` (simless findings:72-73) | no `UIDeviceFamily` and no override, so presumably `.pad` **(inferred)** |
| **`UIDevice`** | the simulated model, `SIMULATOR_MODEL_IDENTIFIER`, idiom | the Mac's; `UIDevice.userInterfaceIdiom` cannot be overridden (simless findings:93) | not addressed |
| **Fonts and text metrics** | iOS CoreText and the iOS font set from the runtime, as in the Simulator | macOS CoreText with the iOS-on-Mac text-style table: Dynamic Type doesn't scale without interposing `CTFontDescriptor*`, text is 2–4 % wider than in the Simulator, and missing fonts fall back to a Helvetica with different line height (simless findings:68,79,80) | uncorrected Catalyst metrics |
| **Safe areas** | from UIKit's `defaultDisplayEdgeInfo` for the device (for example 62/34 pt), set on real scene settings | the Mac window's (20 pt top) unless faked with `additionalSafeAreaInsets` or swizzling (simless findings:148) | **zero**: the view is never in a window; the device frame is decoration only |
| **Screen size and scale** | exactly the device type's (402×874 @3); resizing a window only scales the picture | whatever you set; `displayScale` follows the display the hidden window is on, so pin it (simless findings:69) | point presets plus an explicit bitmap scale (default @2, even for @3 phones) |
| **Controls and materials** | the iPhone's (Liquid Glass "as on a phone", vendor claim) | Catalyst variants: pill buttons, `Form` toggle rows and `List` row heights differ (simless findings:80) | the same Catalyst variants |
| **Dark mode / Dynamic Type** | no switch (light is hard-coded) | trait overrides work for style and size class; Dynamic Type needs CoreText interposition | dark via `overrideUserInterfaceStyle`, no Dynamic Type |
| **Speed** | about 0.6 s to the first frame into a running server (vendor claim), plus a full `xcodebuild` for the simulator | in-process: preview dylib compile + `dlopen` + render; host process start about 1 s **(inferred)** | daemon: `swiftc` dylib compile + about 0.5 s of fixed run-loop waits; one-shot adds `open` + launch + 0.5 s delay |
| **Memory** | app + simns + a few sim daemons (no figures in the repo) | one process, about 30–35 MB host (simless) | one Catalyst process, which grows with every `dlopen` **(inferred)** |
| **Requirements** | **SIP off**, Apple silicon, Xcode + an iOS Simulator runtime, UIScene apps | Apple silicon, Xcode/CLT macOS SDK with iOSSupport; compiling needs `ios-macabi` slices for every binary dependency, retagging does not | CLT, Apple silicon, a single-file view without dependencies |
| **What it can render** | a whole app (any Simulator build, even without source) | a whole app or a view (with a host or kit) | **one `.swift` file**; it cannot import the app's modules |
| **Fragility** | very high: private SPI everywhere (hand-built `FBSWorkspaceScenesClient` ivars, 58 reverse-engineered SFB symbols, the XPC pipe protocol, `mach_ports_register`); tested on macOS 27.2 / Xcode 27.1 / iOS 27.1, 27.0, 26.5, 18.6; "other versions may or may not work" | moderate: public toolchain plus a few interposes and swizzles; behavior follows macOS's Catalyst, and some SwiftUI crashes are idiom-specific | low complexity but fidelity gaps; `/tmp` races; no timeouts |
| **Concurrency / isolation** | many headless apps with their own pasteboards and profile containers | one instance per bundle id under LaunchServices, so use distinct bundle ids for each slot (simless) | one global daemon directory, so effectively single-user |

---

## Limitations

**swiftui-render**
- Input is a single file with `struct Preview: View`. It cannot see app modules, packages, assets, fonts, bundles or
  `@Environment` objects the app injects. That rules it out for "any iOS app" as it stands.
- The default backend is macOS SwiftUI, which misleads anyone who wants iOS pixels. Containers render blank.
- Catalyst fidelity gaps: the idiom is `.pad`, the `UIDevice` is the Mac, the safe area is zero, Dynamic Type is
  missing and text metrics are Catalyst's.
- Fixed waits: a 0.5 s delay plus ten 50 ms layout passes. That is slow, and it still cannot guarantee that async
  content (`task`, `AsyncImage`, animations) has settled.
- No timeouts in one-shot mode, and a 10 s timeout in the daemon. Polling in both directions.
- Global `/tmp` paths, so parallel agents corrupt each other. Request JSON is unescaped.
- `dlclose` does not unload Swift, so a long `preview` session leaks **(inferred)**.
- Repo hygiene: `Formula/swiftui-render.rb` is a template, and CI does not build the daemon.

**SimRun**
- **SIP must be off** (README: "SimRun needs to load its own code into iOS apps, which macOS only allows with SIP
  off"). My **(inferred)** reading of the concrete reason: SimRun injects dylibs into Apple-signed simulator platform
  binaries, which AMFI does not allow while SIP is on. Examples:
  - xpcservices.dylib into `MTLCompilerService`, needed for the first shader compile;
  - `wcd.dylib` and `containermanagerd.dylib` into those sim daemons (`SIMNS_DAEMON_INSERT`);
  - app.dylib into WebKit's helpers.

  Injecting into an ad-hoc-signed app alone would not need SIP off. For a general open-source developer tool this is
  a deal-breaker as a default, and SIP is on here.
- UIScene apps only. Portrait only in practice. No dark mode or Dynamic Type controls.
- Heavy dependence on private SPI and on reverse-engineered behavior of each runtime version. The MTLCompilerService
  crash on iOS 26.5 (`docs/render.md` §4.3) shows how one runtime update can break every app.
- It runs a whole app, not a view: a preview needs a host app built for the simulator, plus a way to choose and render
  one view (`--insert` a dylib or `eval`).
- Runtimes 18.6 and 26.5 have no dyld shared cache in the runtime, so dylibs load from disk and are slower
  (`render.md` §4.3).
- Apps are not sandboxed and the keychain is plaintext. The remote-control feature shares control with anyone who has
  the link.

---

## Licenses

- **swiftui-render**: MIT, "Copyright (c) 2026 swiftui-render contributors" (`vendor/swiftui-render/LICENSE`). Its
  only dependency is swift-argument-parser (Apache-2.0). Copying or adapting code is fine with the MIT notice kept.
- **SimRun**: MIT, "Copyright (c) 2026 Cyandev" (`vendor/SimRun/LICENSE`). The optional remote-control feature
  downloads Google's WebRTC prebuilt by `stasel/WebRTC` (`mk/fetch-webrtc.sh`; WebRTC is BSD-3-Clause). It is not
  needed for rendering. Separately from the license, SimRun's techniques rely on Apple private frameworks
  (`MTLSimImplementation`, `IOSurfaceRemoteServer`, FrontBoardServices, BackBoardServices) from the user's own Xcode
  and runtime. Nothing from Apple is redistributed, but the approach depends on Apple's SPI and license terms for the
  Simulator runtime. That is a policy and stability risk rather than a copyright one.

---

## What loupe should take / change

### Recommendation

**Default render host: a Catalyst-class in-process host.**

- Build the app's code (or its iOS device build products) as Mac Catalyst: compile for macabi when every dependency
  has a macabi slice, otherwise retag `LC_BUILD_VERSION` from 2 to 6 and sign ad hoc, simless-style.
- Load it into a **persistent host daemon**, and render previews by `dlopen`ing small, freshly compiled preview dylibs.

Why this is the default:

- It works with **SIP on** and needs nothing beyond Xcode or the command-line tools.
- It is one lightweight process, which matters on a 16 GB machine.
- It uses public toolchain paths.
- It fails in ways you can diagnose.
- Its speed comes from swiftui-render's daemon idea.

**Fallbacks, in order:**

1. **The real iOS Simulator** (boot one shared device and run the same preview host as a Simulator app). It always
   works with SIP on, has full fidelity, and is the reference for calibration (compare like `simless calibrate`), at
   the cost of memory.
2. **A SimRun-style "sim runtime on the Mac" backend, opt-in only.** Enable it only when `csrutil status` reports SIP
   disabled and the installed macOS, Xcode and runtime match a tested set. It gives near-Simulator fidelity (real
   idiom, `UIDevice`, iOS fonts, safe areas, Dynamic Island) without booting a device. Loupe should drive SimRun
   rather than fork its SPI work: `simrun run --headless --insert loupe-preview.dylib`, then `simrun screenshot`,
   `eval` and `inspect`. That leaves version churn upstream. If SIP is on, don't offer it.

Why not SimRun as the default: the SIP requirement alone disqualifies it for a general dev kit, and it is very fragile
across runtimes. Why not swiftui-render as is: single-file input and uncorrected Catalyst traits.

### Take from swiftui-render

- A persistent UIKit host plus a `dlopen` of each edit, copied to a unique path. Use an `@_cdecl` factory that returns
  a retained `UIViewController` (or a richer C ABI: create, configure traits, render).
- macabi compile flags (`-target arm64-apple-ios<min>-macabi`, macOS SDK,
  `-Fsystem …/iOSSupport/System/Library/Frameworks`) for the preview dylib, compiled against the **app's already-built
  module** (`-I` / `-F` to its build products) so only the preview file is compiled.
- `drawHierarchy` / `UIGraphicsImageRenderer` with an explicit scale. Text dumps of the layer and accessibility trees
  next to the PNG. JSON results with timings.

### Change relative to swiftui-render

- **Put the hosting controller in a real `UIWindow` in a real scene**, sized to the device canvas. Then set:
  - the safe area through `additionalSafeAreaInsets` or swizzled `safeAreaInsets`, with real per-device values;
  - `traitOverrides`: size classes, `displayScale` pinned to the device's (@3 for modern iPhones), style, Dynamic
    Type;
  - the idiom carefully (`.pad` fallback when `Stepper` is on screen, as simless found);
  - CoreText text-style interposition so Dynamic Type sizes match iOS.

  Return the traits actually applied with every render.
- **Device metrics from CoreSimulator device types, as SimRun does.** Read
  `/Library/Developer/CoreSimulator/Profiles/DeviceTypes/*.simdevicetype/Contents/Resources/capabilities.plist`
  (`ScreenDimensionsCapability`, `DeviceCornerRadius`, `idiom`) instead of hard-coding 390×844 @2. Safe-area values:
  SimRun takes them from the sim UIKit's `UISApplicationSupportDisplayEdgeInfo`. In Catalyst that class is probably
  not available **(inferred)**, so ship a table checked against the Simulator.
- **IPC:** a unix socket or XPC with request IDs, not `/tmp` trigger files and polling. Use one directory per session
  (or per agent) so renders run in parallel, timeouts everywhere, and properly encoded JSON.
- **Settling:** wait until layout is idle and CA transactions have committed, plus a short upper bound, instead of a
  fixed 0.5 s. Optionally freeze animations by setting `UIView.setAnimationsEnabled(false)` and `CATransaction` to
  zero duration.
- **Recycle the host** after N loads or above a memory threshold, because `dlclose` does not reclaim Swift images.
- **No macOS `ImageRenderer` default.** Never present macOS SwiftUI output as an iOS preview.
- Draw device chrome only as an optional overlay, and make the layout respect the real safe area underneath.

### Take from SimRun (even without its runtime)

- **Headless isolation as a principle:** each render or app instance gets its own pasteboard name, data container
  ("profile") and environment, so parallel agents never collide with each other or with the user.
- **An accessibility-based query and act API** (`simrun eval`, Playwright-style locators and `expect` with retries)
  as the model for loupe's interaction layer.
- **IOSurface frame readback** with tear-free buffer ownership (4 owned buffers plus frame acks), if loupe ever streams
  frames rather than taking single shots.
- **Converting device builds** (retag, rename `__RESTRICT`, re-sign ad hoc) is the same family of Mach-O edits that
  the Catalyst retag path needs. Share one Mach-O utility.
- Document known gaps clearly (SimRun's `reference.md` "Known gaps" is a good model) and report fidelity limits
  alongside each render.
