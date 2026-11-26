# simless (abacusai/simless): source study

Studied at `vendor/simless` commit `c827034` (simless 0.7.4, 2026-11-13). Everything below was read from source, not run. Paths are relative to `vendor/simless/`. Where I couldn't confirm something from the code, I mark it **(unsure)**.

## Summary

simless runs an app's real **iOS device build** (`generic/platform=iOS`, unsigned) as a plain Mac process. It does this by rewriting each Mach-O's `LC_BUILD_VERSION` platform from iOS (2) to Mac Catalyst (6), signing ad hoc, and starting the executable with `posix_spawn` and an injected runtime dylib (`DYLD_INSERT_LIBRARIES`). That needs no simulator, provisioning, install, window server or visible window.

Two pieces of code sit inside that process:
- **SimlessKit**, a `#if DEBUG` Swift file copied into the app target. It serves newline-delimited JSON (NDJSON) over TCP on 127.0.0.1 and mounts registered SwiftUI fixtures in a sceneless hidden `UIWindow` with emulated traits and safe areas. It returns an accessibility tree and, on request, a PNG.
- **SimlessRuntime**, the injected dylib. It holds the private-API work: CoreText interposing for Dynamic Type, keychain/tmp interposing, touch injection, a test runner, and a fake XCUITest backend.

Hot reload compiles the edited files, plus every view between a fixture and the edit, into a dylib with its own module. That module `@testable import`s the app and shadows the edited types. The host `dlopen`s it and rebuilds the fixture registry from the patch's copy of `simlessFixtures`. This is **preview-style reload**: the running app's own code is not swapped.

## Architecture

```
 agent ─► simless CLI (Sources/simless, SwiftPM exe, macOS 15+)
            │
            ├─ xcodebuild build-for-testing  -destination generic/platform=iOS
            │     CODE_SIGNING_ALLOWED=NO, SWIFT_ACTIVE_COMPILATION_CONDITIONS+=SIMLESS,
            │     COMPILATION_CACHE_CAS_PATH=~/Library/Caches/simless/CompilationCache
            │     DerivedData: ~/Library/Caches/simless/work/<hash>-<worktree>/DerivedData
            │
            ├─ Slots/Native.prepare: cp -c (APFS clone) Debug-iphoneos/App.app → slots/<id>.simlessN/Native/
            │     Info.plist: CFBundleIdentifier=<id>.simlessN, LSUIElement, LSBackgroundOnly, UIDeviceFamily+=2
            │     MachO.retagForCatalyst (2→6, minos≥14.0) + install_name_tool -add_rpath /System/iOSSupport/usr/lib/swift
            │     codesign -f -s - (inside-out)      + SimlessRuntime.dylib (built once per Xcode, retagged, ad hoc)
            │
            ├─ Native.spawn (posix_spawn, setsid)  env: DYLD_INSERT_LIBRARIES=SimlessRuntime.dylib,
            │     HOME/CFFIXED_USER_HOME/TMPDIR=slot home, SIMLESS_*      args: --simless-port N --simless-idle S
            │                       │
            │                       ▼
            │   ┌──────────────── render host process (the user's app, hidden) ───────────────┐
            │   │ SimlessRuntime (constructor in interpose.c): interposers, swizzles,           │
            │   │   NativeHost.install, NetworkGuard, Permissions, Idiom, …                     │
            │   │ App.init → SimlessHost.startIfRequested() (SimlessKit, in the app target)     │
            │   │   → NWListener 127.0.0.1:N, NDJSON: stats | render | tree | load | stop | ui.* │
            │   │   → registry (simlessFixtures + #Preview dylib + patches)                      │
            │   │   → sceneless UIWindow (simless_runtime_window) + UIHostingController          │
            │   └──────────────────────────────────────────────────────────────────────────────┘
            │                       ▲  TCP NDJSON (LineClient)
            ├─ render/act ──────────┘
            └─ reload: PatchScope → swiftc -emit-library (iphoneos SDK, -undefined dynamic_lookup)
                       → retag+ad hoc sign → cp into host tmp → {"cmd":"load","file":…} → dlopen
```

Components:

| Component | Where | Role |
|---|---|---|
| CLI | `Sources/simless/*.swift` (about 9k lines) | build, slot prep, launch, render formatting and checks, reload scoping and compiling, tests, GC |
| SimlessKit | `Templates/SimlessKit.swift` (MIT-0, copied into the app by `simless init`) | in-app render server, fixture registry, a11y tree collection, PNG, patch loader, headless tricks |
| Fixtures | `Templates/SimlessFixtures.swift` → app's `SimlessFixtures.swift` | `@MainActor func simlessFixtures(_ r: SimlessRegistry)` with `r.add("Name") { View }` |
| SimlessRuntime | `Runtime/*.swift,*.c,*.m`, built by `RuntimeBuild.compiled()` with `swiftc -target arm64-apple-ios17.0`, then retagged | injected into every host: interposers, swizzles, UI automation, test runner, network and permission guards |
| XCUI shim | `Templates/XCUI/SimlessXCUI.swift` | `XCUIApplication`/`XCUIElement`/… re-implemented, compiled with the UI test sources for macOS, so it shadows XCTest's types |
| SimlessAgent | `Agent/main.swift` | **dfi mode only**: a Full Disk Access helper that places patches in sandbox containers. Not needed in native mode |
| Global state | `~/Library/Caches/simless/state.json`, `locks/` (flock) | slot to port/worktree assignment. Ports come from 47800–65000 |

## How it works, step by step

### 0. `simless init` (`main.swift: cmdInit`)
- `findProject(in:)` scans up to depth 3 for a single `.xcodeproj`. It **skips `.xcworkspace`**, `Pods`, `vendor` and similar folders. `xcodebuild -list -json` picks the scheme (the project base name, else the first scheme), the app target and the test target (`<App>Tests`).
- It works out the source folder and checks that the kit folder sits in one of the app target's **synchronized folders**: `PBX.synchronizedFolders` for pbxproj, `XCProject` for Xcode 27's JSON `project.xcproj`. Otherwise it tells the user to add the files by hand.
- It copies `SimlessKit.swift` (always overwritten) and `SimlessFixtures.swift` (only when new) into `<App>/Simless/`.
- It writes `.simless.json` (`Config` in `Project.swift`). `Workspace.localPackages` adds the local packages.
- `insertHook(in:)` looks for `@main struct X: App` by regex and inserts `#if DEBUG && os(iOS) SimlessHost.startIfRequested() #endif` into `init()`, creating `init()` if needed. **UIKit `@main AppDelegate` apps aren't matched**, so the hook has to be added by hand.
- `init --template <dir>` covers xcodegen: it reads `xcodegen dump` and prints the `project.yml` change instead of editing anything.

### 1. Build (`Project.swift: Workspace.build`)
- `xcodebuild build-for-testing -project P -scheme S -configuration Debug -destination generic/platform=iOS -derivedDataPath <work>/DerivedData` plus `Workspace.buildSettings`:
  `-skipMacroValidation -skipPackagePluginValidation CODE_SIGNING_ALLOWED=NO COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_CAS_PATH=… COMPILER_INDEX_STORE_ENABLE=NO GCC_GENERATE_DEBUGGING_SYMBOLS=NO SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) SIMLESS`.
  If the scheme has no test action, it falls back to `build`.
- It doesn't pass **`-jobs`**. Concurrency is limited by a machine-wide token lock: `buildConcurrency` or `activeProcessorCount/5` full builds at once (`withBuildToken`), plus one xcodebuild per worktree build folder (`withBuildFolder`).
- `captureSettings` runs `xcodebuild -showBuildSettings -json` (by scheme and destination, falling back to `-target -sdk iphoneos`). It stores module name, `IPHONEOS_DEPLOYMENT_TARGET`, `SWIFT_VERSION`, `SWIFT_DEFAULT_ACTOR_ISOLATION`, `SWIFT_UPCOMING_FEATURE_*` (and `SWIFT_APPROACHABLE_CONCURRENCY` mapped to two features), conditions, bundle id, `WRAPPER_NAME` and `TARGETED_DEVICE_FAMILY`. Patches are compiled from these.
- `snapshotSources()` hashes every Swift source (app source dirs plus local package modules) and keeps APFS clones of them. Later reloads diff against these clones declaration by declaration. `BuildState` records every input file (size, mtime, ctime, inode, hash) so `simless test` can tell when to rebuild.
- In parallel: `RuntimeBuild.prebuild()`, package test builds (`Packages.buildTests`), test host prewarm (`TestEngine.prewarm`) and `Previews.build`.
- A failed build calls `restoreSnapshot(previous)`, so the host keeps running the last good build and reload diffs stay correct.

### 2. Turning the iOS build into a Mac process ("native mode": `Native.prepare`, `MachO.swift`)
1. `Slots.stop`, then `cloneWritable` (`cp -c -R` APFS clone plus `chmod -R u+w`, because SwiftPM xcframework copies are read-only) from `Debug-iphoneos/<App>.app` to `slots/<bundle>.simless<N>/Native/<App>.app`. It removes `embedded.mobileprovision` and old `SimlessPatches`.
2. Extensions (`PlugIns/*.appex`) and `Watch/` are kept and re-identified under the slot id (`Slots.reidentify` rewrites every Info.plist string equal to or prefixed by the old id), or removed when `embeddedBundles: false`.
3. Info.plist (`editInfo`): `CFBundleIdentifier = <id>.simlessN` (macOS runs one instance per bundle id, hence a slot per worktree), `LSUIElement = true`, `LSBackgroundOnly = true`. It also appends `2` to `UIDeviceFamily`, so an iPhone-only app gets the iPad idiom instead of the phone idiom, which crashes `Stepper` at launch.
4. `MachO.retagForCatalyst(path)`: for each slice (thin or fat, `0xcafebabe`/`0xcafebabf`), it walks the load commands. On `LC_BUILD_VERSION` (0x32) with platform 2 it `pwrite`s platform 6 (`PLATFORM_MACCATALYST`) and raises `minos` to 14.0 if lower. On `LC_VERSION_MIN_IPHONEOS` (0x25) it shells out to `xcrun vtool -set-build-version maccatalyst 14.0 14.0 -replace`. It applies to every Mach-O in the bundle (`MachO.binaries` finds files by magic), the main executable last.
5. `MachO.addCatalystSwiftRpath`: if a binary loads `@rpath/libswiftX.dylib` that exists only under `/System/iOSSupport/usr/lib/swift` (checked with `_dyld_shared_cache_contains_path`), it runs `install_name_tool -add_rpath /System/iOSSupport/usr/lib/swift`. dyld doesn't search iOSSupport for `@rpath` loads (e.g. `libswiftCoreNFC`).
6. `Native.signInsideOut` → `signAdHoc` runs `codesign -f -s - --timestamp=none`, deepest bundles first, parallel per depth. No identity, profile or entitlements. Ad hoc without hardened runtime means no library validation, so `DYLD_INSERT_LIBRARIES` works.
7. It copies the retagged, ad-hoc-signed `SimlessRuntime.dylib` into the slot (`RuntimeBuild.nativeDylib`). It stages iPhoneOS's `_Testing_UIKit.framework` (retagged) for test hosts and creates the slot home (`Documents`, `Library/Caches`, `Library/Preferences`, `tmp`).
- Launch (`Slots.launchNative` → `Native.launch` → `Native.spawn`): `posix_spawn` with `POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT`, stdout/stderr to `<slot>/host.log`, cwd `/`, a minimal env (USER, LOGNAME, SHELL, LANG, PATH), plus:
  - `RuntimeHost.baseEnvironment`: `SIMLESS_HEADLESS=1`, `SIMLESS_SLOT_ID`, `SIMLESS_DEVICE_MODEL`, `DYLD_INSERT_LIBRARIES`, `SIMLESS_ORIGINAL_BUNDLE_ID`, `SIMLESS_NETWORK` (the policy JSON).
  - `Native.environment`: `SIMLESS_NATIVE=1`, `CFFIXED_USER_HOME`/`HOME`/`TMPDIR`/`SIMLESS_TMPDIR`/`SIMLESS_CACHEDIR` in the slot, `MallocSpaceEfficient=1` for render hosts, and the isolation variables.
  - Arguments: `--simless-port N --simless-idle S`, plus `--simless-locale L -AppleLanguages (L) -AppleLocale L` for `--locale`.
  - It polls `{"cmd":"stats"}` every 50 ms, restarting after 10/20/30 s. It gives up after 3 exits in a row (treated as an app startup crash) or after 60 s. Then it calls `Previews.load` and `reapplyPatch`.
- **Why it works** (from `docs/findings.md`): iOS device and Catalyst code is the same arm64 code against `/System/iOSSupport`. Only the platform tag decides whether macOS needs a provisioned "Designed for iPad" install. A **simulator** build retagged the same way dies with `_mainSceneIdentifier should have been set by now!`, so it has to be the device slice. Every image in the process needs the tag, so patches, test bundles and the runtime are retagged too. Zippered Mac frameworks (XCTest) load as they are.
- What the injected runtime replaces so the app keeps its sandbox-like behavior (`Runtime/Native.swift`, `Runtime/native.c`):
  - `confstr(_CS_DARWIN_USER_TEMP_DIR / _CACHE_DIR)` is interposed, because `NSTemporaryDirectory` ignores `TMPDIR` in unsandboxed apps.
  - `SecItemAdd/CopyMatching/Update/Delete` are interposed onto a per-slot file keychain (generic and internet passwords only). Without an app identifier the real keychain returns `-34018`.
  - `isiOSAppOnMac` is swizzled to true on every class of `ProcessInfo`'s hierarchy (`_NSSwiftProcessInfo` has its own getter).
  - `UserDefaults initWithSuiteName:` suites are renamed under the slot id.
  - AppKit menus are suppressed (`UINSMenuController showContextMenu:…`, `NSMenu popUp…`), because their tracking loops block the main thread.
- The legacy **`dfi` mode** (`"mode":"dfi"`) builds for `platform=macOS,arch=arm64,variant=Designed for iPad`. It re-signs with the team's wildcard dev profile and installs via `xcodebuild test-without-building -only-testing:<Tests>/SimlessInstallOnly` (`Slots.install`). Launch is `open -g -j`, and live reload needs SimlessAgent with Full Disk Access. Native mode replaced it, and loupe doesn't need it.

### 3. In-app host (`Templates/SimlessKit.swift`, `SimlessHost`)
- `startIfRequested()` does nothing unless the process has `--simless-port` or `SIMLESS_HEADLESS=1`. On the Mac (`isiOSAppOnMac`) it then:
  - consumes sandbox extensions (`sandbox_extension_consume`, dfi only)
  - redirects app-group containers (swizzles `containerURLForSecurityApplicationGroupIdentifier:` to `~/Library/SimlessAppGroups/<group>`)
  - `dlopen`s `SIMLESS_TEST_BUNDLES`
  - runs `suppressWindowOrdering()`: no-op IMPs for `orderWindow:relativeTo:`, `orderFront:`, `makeKeyAndOrderFront:` and `orderFrontRegardless` on `NSWindow` and `UINSWindow`
  - runs `goHeadless()`: `NSApplication setActivationPolicy:` 2 (prohibited), `hide:`, then `setAlphaValue:0` and `setIgnoresMouseEvents:YES` on every NSWindow, all through the ObjC runtime
  - adds an observer that re-hides on `UIWindow.didBecomeVisibleNotification`
- `start(port:)`, on the next main-queue turn:
  - an idle-exit timer (30 min by default)
  - `enableAccessibilityAutomation()` (`dlopen /usr/lib/libAccessibility.dylib`, `_AXSSetAutomationEnabled(true)`; without it SwiftUI's in-process a11y tree is empty)
  - `simlessFixtures(registry)` and `loadBundledPatch()`
  - creates the render window
  - an `NWListener` TCP on `127.0.0.1:<port>`, on the main queue. It exits with code 75 if the port is taken.
- **Transport**: NDJSON over TCP loopback, with no authentication. Commands: `stats`, `render`, `tree`, `load`, `stop`, and `ui.*`, which are forwarded in-process to the runtime via `dlsym(RTLD_DEFAULT, "simless_runtime_ui")`. The CLI side is `LineClient` in `Host.swift`, with per-socket `SO_RCVTIMEO`. Test and UI hosts instead talk to the runtime's own BSD-socket server (`Runtime/Runtime.swift: Server`, `SIMLESS_RUNTIME_PORT`). It re-listens when its fd is closed (`EBADF`/`ECONNABORTED`; cause unknown), and request ids (`rid`) make retries idempotent.
- **Fixture registry**: `SimlessRegistry.add<V: View>(name, make)` stores `() -> AnyView`. It is **SwiftUI-only**; UIKit needs a hand-written representable. A patch builds a fresh registry and swaps it in.

### 4. Render (`SimlessKit: mount/finish/collect`, CLI `Render.swift`)
- CLI: `Render.request` sends `{"cmd":"render","fixture","style","width","height","safeTop","safeBottom","image","textSize","idiom","settleMs"}`. The canvases (`Render.canvases`) are:

  | Canvas | Size (pt) | Safe area top/bottom (pt) |
  |---|---|---|
  | iphone | 402×874 | 62/34 |
  | iphone-small | 375×667 | 20/0 |
  | iphone-max | 440×956 | 62/34 |
  | ipad | 820×1180 | 24/20 |

  Portrait only; there are **no landscape canvases**.
- **Window**: on the Mac, `simless_runtime_window(w,h)` in the runtime returns a retained `UIWindow(frame:)` with **no scene**. It lives in the runtime because `UIWindow(frame:)` is deprecated in iOS 26 and the kit must not add warnings to app builds. The window gets `isHidden = false`. In a simulator (calibrate), the window joins the connected `UIWindowScene` at `windowLevel .alert+1`.
- **mount**:
  - `UIHostingController(rootView:)`, with `.environment(\.dynamicTypeSize)` for `--text-size`
  - `overrideUserInterfaceStyle` for light or dark
  - `traitOverrides.displayScale = 2` (the hidden window can land on a 1× display)
  - `traitOverrides.horizontalSizeClass` is compact when width < 600, regular otherwise; `verticalSizeClass` is always regular
  - `traitOverrides.preferredContentSizeCategory`
  - `traitOverrides.userInterfaceIdiom = .phone` only on `--idiom phone`
  - on the Mac: `additionalSafeAreaInsets = (safeTop, 0, safeBottom, 0)` (the emulated notch and home indicator), `view.tintColor` = the app's accent color or iOS blue, and `UISwitch.appearance().onTintColor` = iOS green
  - `window.rootViewController = host`, `layoutIfNeeded`
  - `render` spins `RunLoop.main` for 16 ms. `renderSettled` reads the tree once (so a `Menu` label gets filled in), then lets the main queue turn in 16 ms frames until `settleMs` has passed.
- **Tree** (`collect`): a VoiceOver-style walk. An element with `isAccessibilityElement` is a leaf. Otherwise it uses `accessibilityElements`, then `accessibilityElementCount/ElementAt`, then `subviews`, up to depth 80.
  - Frames are `accessibilityFrame` relative to the host view's own `accessibilityFrame.origin`.
  - `accessibilityIdentifier` is read via KVC, because SwiftUI elements don't conform to `UIAccessibilityIdentification`.
  - Roles come from traits: button, link, search, header, image, adjustable, text, element. `switch` comes from `.toggleButton`; `field` from `UITextField`/editable `UITextView`.
  - Each node is marked `system` when its class starts with `_UI`.
  - A missing label falls back to the `automationElements` static texts (Mac `Menu` labels).
  - It skips split-view separators and elements with non-finite frames.
- **PNG**: `UIGraphicsImageRenderer` at scale 2, with `host.view.drawHierarchy(in:afterScreenUpdates: true)`, returned as base64 in the JSON.
- **Traits are echoed back** (size classes, trait idiom, `UIDevice` idiom, safe area, onMac) and printed on every render.
- **Settling** (`Render.held`): a sceneless window has nothing driving screen updates, so UIKit views SwiftUI inserts later (e.g. a List after `.task`) never get committed. The CLI sends `ui.update`, which runs `ScreenUpdates.apply()` in `Runtime/UIAutomation.swift`. That calls `root.snapshotView(afterScreenUpdates: true)` (40–70 ms) only when a listed view has `window == nil` or a `UICollectionView` reports `hasUncommittedUpdates`. The CLI re-reads with `tree` while things keep changing, for up to 1 s. Screens with 5 elements or fewer get an extra look after 100 ms.
- **Stepper workaround** (`Render.avoidStepperCrash`): under `--idiom phone`, SwiftUI's `DefaultStepperStyle` resolves to itself until the stack overflows on the Mac. Before a phone-idiom render, the CLI renders the fixture once under the iPad idiom. If it finds `#Increment`/`#Decrement` nodes, it keeps the iPad idiom. It caches the result per build and patch in `stepper-fixtures.json`. If the host crashes, `CrashReport.summary` reads `~/Library/Logs/DiagnosticReports/*.ips`, the CLI relaunches the host and retries with the other idiom.
- **Checks** (`Render.findIssues`): unlabeled interactive elements, text fields without label or placeholder, zero size, partial clipping at the left or right edge, tap targets under `minTapTarget` (44 pt by default; system, switch, field and stepper halves are exempt), duplicate text, and overlapping controls. `checks.ignore` and `hide` filter the results. Elements entirely off screen count as "below the fold".
- `--locale` relaunches the host (the language is process-wide). `--matrix` renders {light, dark} × {iphone, iphone-small, ipad}.

### 5. Reload (`main.swift: cmdReload`, `Patch.swift`, `PatchScope.swift`)
1. **Edited files**: `ws.changedSources()` compares content hashes with the snapshot from `up`. If the kit changed, it runs a full `up`. If edits were reverted, it restarts the host on the build.
2. **Scope** (`PatchScope.scope`): a **regex-based** parse (no SwiftSyntax) splits each file into top-level declarations ("chunks"). A type and its extensions form one node, and edges come from identifiers in code, with comments and strings blanked first. Edges cross modules only for public/open types along package dependencies.
   - The seeds are the chunks whose text differs from the build-time clone.
   - From a view, only views that name it are affected; from logic, everything that names it is. "View" is a heuristic: conforms to `View`/`ViewModifier`/`*Style`/`*Representable`/`UI*View|Controller|Cell…`, or contains `some View`, `AnyView` or `@ViewBuilder`.
   - Each fixture's closure in `SimlessFixtures.swift` is tokenized (`fixtureTokens`). Each fixture gets the affected nodes on its path. Others that reach the edit are reported **stale**.
   - With `--render X`, the patch covers X plus whatever the previous patch covered, when that fits.
   - **It throws "patch can't cover"**, which triggers a full rebuild, when:
     - an extension of an external type changed
     - a non-private top-level func or var changed
     - more than 40 files would be patched (`maxFiles`)
     - the modules involved have different Swift version, isolation or feature settings
   - In every included file, chunks that aren't patched are **blanked** (lines and `#if`s are kept), so they resolve to the app's copy. This avoids "ambiguous use" for extension members.
3. **Compile** (`Patch.compile`):
   - Each source copy gets `@testable import <AppModule>` (plus any package modules involved) prepended. The fixtures file always goes in.
   - The entry file is:
     ```swift
     @_cdecl("simless_patch_entry") nonisolated public func simless_patch_entry(_ registry: UnsafeMutableRawPointer) {
         MainActor.assumeIsolated { simlessFixtures(<registry>); <re-register previews via NSClassFromString("SimlessPreviewRegistrations")> } }
     ```
   - The command is `xcrun swiftc -module-name SimlessPatch<n>x<patch>x<t> -emit-library -target arm64-apple-ios<deployment> -sdk <iphoneos> -Onone -swift-version V -I/-F <Debug-iphoneos> -Xcc -I<Debug-iphoneos>/include -Xlinker -undefined -Xlinker dynamic_lookup -suppress-warnings -module-cache-path <work>/ModuleCache -j <files+1>`, plus `-default-isolation`, `-enable-upcoming-feature …` and `-D <conditions>`.
   - It also passes `-Xcc -fmodule-map-file=` for every generated module map in `Intermediates.noindex/GeneratedModuleMaps-iphoneos`, every `module.modulemap` under `SourcePackages/checkouts` (via `find`, cached), and `Products/include`, with matching `-Xcc -I` umbrella dirs.
   - Compiler errors are mapped back to the original `file:line` (`compilerErrors`, offset by the number of import lines).
   - The result is retagged and signed ad hoc (`Native.adopt`).
   - Undefined symbols resolve at `dlopen` time against the app image. The docs say the app's `*.debug.dylib` (Xcode's `ENABLE_DEBUG_DYLIB`, on by default for Debug). Nothing in the code checks or forces that setting **(unsure** how this behaves with `ENABLE_DEBUG_DYLIB=NO`; `@testable` also relies on `ENABLE_TESTABILITY=YES`, which is the Debug default).
4. **Load** (`Patch.liveNative`): it copies the dylib into the host's tmp (which `confstr` points into the slot; anything outside the slot is refused) and sends `{"cmd":"load","file":name}`. The kit refuses files with a `com.apple.quarantine` xattr. It calls `dlopen(path, RTLD_NOW|RTLD_LOCAL)` and `dlsym("simless_patch_entry")`, builds a fresh registry, swaps it in and unlinks the file. If loading fails in native mode, the host restarts and the patch loads again. Only the newest 3 patches are kept. `Slots.reapplyPatch` reloads the latest patch after any relaunch.
5. **No interposition and no `@_dynamicReplacement`.** `findings.md` explains why: a replaced `body` changes its opaque `some View` type, but conformance witnesses keep reading the old type's layout, which gives garbage or a crash. Shadow copies are safe; the catch is that **only code reached through the fixture registry sees the edit**. The live app state, navigation and `root`'s stored state are rebuilt from scratch.
6. **Fallback**: a compile failure or a "can't cover" scope triggers `cmdUp` (a full build), unless `--no-fallback` is given.

### 6. `#Preview` and `root` discovery (`Previews.swift`)
- At `up`, for every app-target file with `#Preview` or `PreviewProvider`, it generates a copy. Each preview becomes `simlessPreviewN(r)`, which registers `"<File>.<name or index>"` in place. Line numbers are kept and everything else is blanked, as in patches. `@Previewable` becomes `@State` in a small wrapper view.
- `simlessPreviewContent` overloads wrap `UIViewController`/`UIView` bodies in representables, so UIKit previews work.
- `root` rewrites the `@main App` as a view: its properties, the first `WindowGroup`'s content as `body`, and view-compatible scene modifiers. `@UIApplicationDelegateAdaptor` maps to `simlessAppDelegate(Type)` (reads `UIApplication.shared.delegate`).
- These compile into a separate dylib (`Previews.build`) loaded after host start. It exposes `@objc(SimlessPreviewRegistrations) registerInto:`, so patches can re-register into their fresh registry.
- A preview that doesn't compile is dropped with the compiler's reason, then the rest are rebuilt (a few rounds).
- **Only the app target's previews are generated, not those in local packages** ("it's in a local package; only the app target's previews are generated").

### 7. Actions (`Act.swift` → kit `ui.*` → `Runtime/UIAutomation.swift`, `Runtime/touch.m`)
- `simless act <fixture> tap "#id|label" type "#id" "text" swipe up [on X] longpress X wait ms`: the CLI mounts the fixture with `render`, gets a `ui.snapshot` (XCUITest-style tree with `ref`, `generation` and `hittable`), resolves the query, then sends `ui.tap`/`ui.type`/`ui.swipe`/`ui.drag` with coordinates and ref. After each step it sends `ui.idle`; at the end, `ui.update` and `tree`.
- The runtime runs each command as a `CFRunLoopPerformBlock` on the main run loop, not `DispatchQueue.main`, so the app's own `main.async` work can drain while it spins. ObjC exceptions are caught (`catch.m`).
- **Tap precedence** (`UIAutomation.perform "ui.tap"`): emulated alert button, emulated menu, share sheet, date picker, long-press edit/context menu, button menu, stepper (`accessibilityIncrement`/`Decrement`), keyboard toolbar control. Then **`accessibilityActivate()`** for SwiftUI elements with an action (and for an automation child or `accessibilityContainer` chain). Only otherwise does it send a real touch.
- **Touch injection** (`touch.m: simless_touch`):
  - It builds a `UITouch` with private setters (`setWindow:`, `setView:`, `setPhase:`, `setTimestamp:`, `_setLocationInWindow:resetPrevious:`, `_setIsFirstTouchForView:`, `setIsTap:`, `_setHidEvent:`) and an `IOHIDEventCreateDigitizerEvent` hand event with `IOHIDEventCreateDigitizerFingerEventWithQuality` appended.
  - It puts the touch into `[UIApplication _touchesEvent]` (`_clearTouches`, `_addTouch:forDelayedDelivery:`, `_setHIDEvent:`, `_setTimestamp:`) and calls `-[UIApplication sendEvent:]`.
  - For SwiftUI gestures it calls `-[UIView _hitTestWithContext:]` with a `_UIHitTestContext`. macOS 26 has `initWithPoint:radius:event:`; macOS 15 has `initWithPoint:radius:` plus `setEvent:`. That finds the gesture container, and `-[UITouchesEvent _addGestureRecognizersFromContainer:toTouch:]` attaches its recognizers.
  - Drags are fixed small steps at finger pace. Swipes ease off over the last fifth. Gliding scroll views are stopped with `_stopScrollingAndZoomingAnimations`.
- **Typing**: tap the field (a real touch gives it focus, with a `becomeFirstResponder` fallback), then `UIKeyInput.insertText` per character on the window's `firstResponder` (KVC). `\u{8}` deletes. Keyboard notifications and frames are faked (`Keyboard` in UIAutomation).
- **Idle** (`Idle.wait`): waits for no running layer animations, no decelerating scroll views and no presentations in flight.

### 8. Calibrate (`Calibrate.swift`)
- `simctl create simless-calibrate <device> <runtime>`, boot, `xcodebuild build` for the simulator, `simctl install`, then `simctl launch <bundle> --simless-port <port+1000>`.
- The same SimlessKit serves renders from real iOS: its window joins the app scene, with real safe areas, and `stats` reports `screen`.
- For each fixture it renders on both sides with the simulator's screen size and safe areas. It aligns the trees by role, label and id (LCS) and reports missing elements and frames off by more than 2 pt. `--png` writes both images plus a `report.md`. It deletes the simulator at the end.
- It is the only command that boots a simulator.

### 9. Tests (summary)
- **Unit tests** (`TestEngine.swift`, `Runtime/TestRunner.swift`):
  - A warm test host (a slot copy) gets the runtime and `DYLD_FRAMEWORK_PATH` set to Xcode's MacOSX platform `Library/Frameworks:PrivateFrameworks`.
  - It `dlopen`s `.xctest` bundles from `PlugIns` (app targets) or from package `build-for-testing` output (retagged and signed).
  - Swift Testing runs through `swt_abiv0_getEntryPoint` (from `dlsym`). XCTest runs through `XCTestSuite defaultTestSuite` plus an `XCTestObservationCenter` observer, and `setActiveTestConfiguration:` so attachments work.
  - It handles sharding across hosts by historical wall time, crash bisection, flaky reruns and a `--timeout`.
- **UI tests** (`UITestEngine.swift`):
  - The UI test sources are rewritten by `PlatformConditions` (`#if os(iOS)` and similar take the iPhone simulator's answers) and compiled for `arm64-apple-macos14.0` together with `Templates/XCUI/SimlessXCUI.swift`, whose `XCUIApplication`/`XCUIElement`/… shadow XCTest's.
  - They run with `xcrun xctest`. `XCUIApplication.launch()` spawns a UI host (`SIMLESS_UI=1`, so `Headless.install()` runs and there is no `SIMLESS_HEADLESS`) and drives it over the runtime socket with the same `ui.*` commands.
  - Alerts (`NSAlert beginSheetModalForWindow:` intercepted), menus, the share sheet, date pickers and the keyboard are emulated iPhone-style (`NativeAlerts`, `Menus`, `ShareSheet`, `DatePickers`). Permission requests are auto-denied (`Permissions.swift`).

## Key techniques and private APIs

| Technique | Symbols / mechanism | Why | Where |
|---|---|---|---|
| Run an iOS device binary as a Mac process | `LC_BUILD_VERSION.platform` 2→6 (`PLATFORM_MACCATALYST`), `minos` ≥ 14.0; `vtool -set-build-version maccatalyst` for `LC_VERSION_MIN_IPHONEOS`; ad hoc `codesign -s -` | macOS runs Catalyst-tagged, ad-hoc-signed code without provisioning; works with SDKs that lack `ios-macabi` slices | `MachO.swift`, `Native.swift` |
| Find iOS-only Swift libs | `install_name_tool -add_rpath /System/iOSSupport/usr/lib/swift`, `_dyld_shared_cache_contains_path` | dyld doesn't look in iOSSupport for `@rpath` loads | `MachO.addCatalystSwiftRpath` |
| Inject code without app changes | `DYLD_INSERT_LIBRARIES` + `__attribute__((constructor))` | allowed for ad hoc signatures without hardened runtime | `Runtime/interpose.c` |
| dyld interposing | `__DATA,__interpose` section: `CTFontDescriptorCreateWithTextStyleAndAttributes` (drops `NSCTFontTargetEnvironmentAttribute`, sets `kCTFontTextStylePlatformAttribute`=0), `CTFontDescriptorGetTextStyleSize` (platform −1→0) | the iOS-on-Mac text-style table has one size per style, so Dynamic Type wouldn't scale | `Runtime/interpose.c` |
| Sandbox-like isolation without a sandbox | interpose `confstr`, `SecItemAdd/CopyMatching/Update/Delete`; `CFFIXED_USER_HOME`/`HOME`; swizzle `UserDefaults initWithSuiteName:`, `isiOSAppOnMac` | per-slot tmp/cache/keychain/prefs; the app keeps iOS-on-Mac branches | `Runtime/native.c`, `Runtime/Native.swift` |
| Optional real sandbox | `sandbox_init_with_parameters` (called from C) with an SBPL profile | `isolate: true` on shared build machines | `Runtime/Isolation.swift`, `native.c` |
| Headless app | `NSApplication setActivationPolicy:`(2), `hide:`, NSWindow `setAlphaValue:`/`setIgnoresMouseEvents:`, no-op `orderWindow:relativeTo:`/`orderFront:`/`makeKeyAndOrderFront:`/`orderFrontRegardless` on `NSWindow`+`UINSWindow`; `LSUIElement`+`LSBackgroundOnly` | no window, Dock icon or focus steal; works without an Aqua session | `SimlessKit.swift`, `Runtime/Headless.swift` |
| In-process a11y tree | `_AXSSetAutomationEnabled(true)` from `/usr/lib/libAccessibility.dylib`; `accessibilityIdentifier` via KVC; `automationElements` | SwiftUI vends no tree without an assistive client (the KIF approach) | `SimlessKit.enableAccessibilityAutomation` |
| Sceneless render window | `UIWindow(frame:)` (deprecated), made in the runtime | there's no scene without a window server; it still lays out, draws and vends a11y | `simless_runtime_window` |
| Force pending UIKit updates | `snapshotView(afterScreenUpdates: true)` when `window == nil` or `UICollectionView.hasUncommittedUpdates` | nothing drives a sceneless window's screen updates | `UIAutomation.ScreenUpdates` |
| Trait emulation | `UIHostingController.traitOverrides` (`displayScale`, size classes, `preferredContentSizeCategory`, `userInterfaceIdiom`), `additionalSafeAreaInsets`, `overrideUserInterfaceStyle`; window-level idiom override on `didBecomeVisible`; swizzled `setOverrideTraitCollection:forChildViewController:` keeps the parent's idiom; `UIDevice.model`/`localizedModel` swizzle (and `userInterfaceIdiom` in UI hosts only) | iPhone-like layout on an iPad-idiom Mac process; avoid UIKit idiom-mismatch throws and the `-1` idiom List trap | `SimlessKit.mount`, `Runtime/Idiom.swift`, `Runtime/Headless.swift` |
| Touch synthesis | `UITouch` private setters, `UIApplication _touchesEvent`, `UIEvent _clearTouches/_addTouch:forDelayedDelivery:/_setHIDEvent:`, `IOHIDEventCreateDigitizerEvent`, `IOHIDEventCreateDigitizerFingerEventWithQuality`, `IOHIDEventAppendEvent`, `-[UIView _hitTestWithContext:]`, `_UIHitTestContext`, `-[UITouchesEvent _addGestureRecognizersFromContainer:toTouch:]`, `_stopScrollingAndZoomingAnimations` | mouse events don't reach a hidden window; SwiftUI gesture containers aren't views | `Runtime/touch.m`, `UIAutomation.swift` |
| Accessibility activation | `accessibilityActivate()`, `accessibilityIncrement/Decrement()` | SwiftUI buttons and toggles respond reliably without touches | `UIAutomation.perform` |
| Network off for render hosts | `URLProtocol.registerClass` + swizzled `+[NSURLSessionConfiguration default/ephemeralSessionConfiguration]` that puts a blocking protocol first | real app startup made production calls | `Runtime/Network.swift` |
| Permission prompts off | swizzle request methods (EventKit, UNUserNotificationCenter, AVFoundation, Speech, Photos, Contacts, CLLocationManager, ATT, SKStoreReviewController) to deny | macOS would show real dialogs | `Runtime/Permissions.swift` |
| Bundle id restore | swizzle `Bundle bundleIdentifier`, `bundleWithIdentifier:`, `infoDictionary`, `objectForInfoDictionaryKey:` | slots rename ids; tests expect the originals | `Runtime/Runtime.swift: BundleIDs` |
| Test running without xcodebuild | `swt_abiv0_getEntryPoint` (Swift Testing ABI), `XCTestSuite defaultTestSuite`, `XCTestObservationCenter`, `XCTestConfiguration setActiveTestConfiguration:` | warm hosts, many bundles per launch | `Runtime/TestRunner.swift` |
| App Nap off | `ProcessInfo.beginActivity([.userInitiated, .latencyCritical])` | hidden background apps get throttled | `Runtime/Runtime.swift` |
| Memory | `MallocSpaceEfficient=1` for render hosts | Mac malloc keeps freed pages | `Native.environment` |

## CLI surface

```
simless init [--no-hook] [--template <dir>] [--project P] [--scheme S] [--test-target T] [--kit-dir D] [--force]
simless up [--no-tests] [--json]
simless render <fixture|all> [--dark] [--device iphone|iphone-small|iphone-max|ipad] [--matrix]
        [--png <file|dir>] [--json] [--locale L] [--text-size xs…xxxl|ax1…ax5] [--idiom phone] [--settle ms]
simless act <fixture> <step>...   tap X | type X "text" | swipe up|down|left|right [on X] | longpress X | wait ms
simless reload [files...] [--render <fixture|all>] [--matrix] [--no-fallback] [--dry-run] [--json]
simless test [Target/Class/method...|all] [--skip …] [--timeout s] [--hosts n] [--jobs n] [--agent] [--from file|-] [--allow-missing]
simless test ui [ids...] [--jobs n] [--device iphone|ipad|iphone,ipad] [--timeout s]
simless test --simulator-only
simless calibrate [fixture] [--dark] [--png dir] [--runtime V] [--sim-device NAME] [--idiom phone]
simless status [--json] | doctor [--json] | down [--all] | clean [--all] | agent install | skill install | version
```
- `up --json` and `reload --json` (`JSONReport.swift`) write one JSON object to stdout: `ok`, `mode` (build/patch/restart/none), `seconds`, `files`, `stale`, `current`, `build`/`hostSources`/`sources` ids, and `diagnostics[{file,line,column,severity,message}]`.
- Env knobs: `SIMLESS_MODE`, `SIMLESS_ISOLATE`, `SIMLESS_NETWORK=allow`, `SIMLESS_PERMISSIONS=ask`, `SIMLESS_DYNAMIC_TYPE=0`, `SIMLESS_HOST_IDLE_MINUTES`, `SIMLESS_STANDBY_IDLE_MINUTES`, `SIMLESS_DISK_LIMIT_GB`, `SIMLESS_AGENT=1`, `SIMLESS_TOUCH_DEBUG=1`, `SIMLESS_ROOT`, `SIMLESS_TEAM`.
- `skill install` symlinks `Templates/SKILL.md` to `~/.claude/skills/simless/SKILL.md`.

## Setup steps an app needs
1. An Apple Silicon Mac, macOS 15+, and Xcode 26+ selected (`simless doctor` checks this and 10 GB free disk). The iOS SDK is enough; no simulator runtime is needed except for `calibrate`.
2. A **`.xcodeproj`** (pbxproj or Xcode 27 JSON) with an iOS app target that has `PRODUCT_BUNDLE_IDENTIFIER`. A hosted unit-test target is optional.
3. `simless init`. If the kit folder isn't a synchronized folder of the app target, add `SimlessKit.swift` and `SimlessFixtures.swift` to the app target by hand.
4. The hook `SimlessHost.startIfRequested()` in `App.init()`. It is inserted automatically only for `@main struct …: App`.
5. Optionally guard side-effectful startup with `SimlessHost.isActive`, and use `#if targetEnvironment(simulator) || SIMLESS` for simulator branches.
6. Register fixtures with deterministic data, or rely on `#Preview`s and `root`.
7. `simless up`, then the loop: `simless reload --render X`.

## Limitations and failure modes found in code
- **Project shapes**: `findProject` explicitly skips `.xcworkspace` ("workspaces are not supported yet"). Every xcodebuild call uses `-project`, so CocoaPods workspaces, Tuist and SwiftPM-only apps don't work. More than one project at the shallowest depth needs `--project`.
- **SwiftUI App bias**:
  - The hook insertion, `mainAppFolder` and `root` all need `@main struct X: App`.
  - `SimlessRegistry.add` takes `View` only; UIKit screens need representable wrappers by hand (previews wrap them automatically).
  - The PatchScope "view" heuristics are SwiftUI-centric, though they include `UI*View/Controller` names.
  - **(unsure)** whether calling `startIfRequested()` from a UIKit `application(_:didFinishLaunchingWithOptions:)` works. It is likely, since it only defers to `DispatchQueue.main.async`, but it is untested in this repo.
- **Previews**: only from the app target, not from local packages. A preview that needs a scene or uses unparsed forms is dropped.
- **Hot reload**:
  - It only re-renders fixtures; there is no live-app hot reload.
  - The regex parser can mis-chunk unusual code (nested `#if` around declarations, macros, multi-line attributes).
  - Changes to stored properties or signatures typically fail to compile in the shadow module, which triggers a full rebuild.
  - These trigger a full rebuild: an extension of an external type, a non-private top-level declaration, more than 40 files, mixed module settings.
  - It depends on `-undefined dynamic_lookup` resolving against the app image. That is implicitly `ENABLE_DEBUG_DYLIB` and `ENABLE_TESTABILITY`, neither of which is verified.
  - Patches are compiled with the app's settings only, not per-file `OTHER_SWIFT_FLAGS` **(unsure** whether `OTHER_SWIFT_FLAGS` such as custom `-D` or `-Xfrontend` flags are honored; I saw none read in `captureSettings`).
- **Fidelity** (README, findings):
  - Text renders 2–4% wider.
  - `List` rows are 2 pt taller and `Form` toggle rows 6 pt taller.
  - The idiom is **pad** by default, and `UIDevice.current.userInterfaceIdiom` stays `.pad` in render hosts.
  - `Stepper` crashes under the phone idiom.
  - Missing custom fonts fall back to macOS Helvetica metrics.
  - Image decoding differs, and TextKit measures differently.
  - There are no landscape canvases; vertical size class is always regular.
- **Sceneless window**:
  - `connectedScenes` has no scene for fixtures.
  - The scene-dependent APIs that fixtures can't use include `UIWindowScene`, `requestGeometryUpdate`, scene-based `openURL` and multi-window.
  - Screen updates must be forced via `snapshotView`.
- **Process quirks**:
  - The listener fd gets closed under the host (cause unknown); the runtime re-listens.
  - Hosts occasionally start slowly; the restart patience is 10, 20, then 30 s.
  - The CLI finds hosts by executable path (`proc_pidpath`) and `NSRunningApplication`.
- **Native-mode gaps**:
  - The keychain only supports generic and internet passwords.
  - There are no entitlements or capabilities (iCloud, push, keychain sharing, real app groups).
  - Render hosts block only `URLSession` and `NSURLConnection`; WKWebView and Network.framework get through.
  - `mailto:` and other URL schemes get Mac answers.
  - StoreKit products don't resolve.
- **macOS 15**: an older `_UIHitTestContext` initializer; swipes over charts skip the gesture container; chart press-and-drag selection doesn't work.
- **Security**: the render and runtime servers listen on TCP 127.0.0.1 with no authentication, so any local process can send `load` with a file name. Mitigations: `load` only accepts a bare file name inside the host's tmp, quarantined files are refused, and `isolate` blocks host-to-host connections. Hosts run unsandboxed by default.
- **Disk and memory**:
  - Each worktree gets its own DerivedData (device SDK) under `~/Library/Caches/simless/work/`.
  - The shared CAS compile cache is capped at 8 GB; total disk is capped at 25 GB, enforced on `up`.
  - Each host holds about 30 MB.
  - xcodebuild runs without `-jobs`, and parallel builds are capped only by the `cores/5` tokens. **On a 16 GB machine loupe should pass `-jobs 4` and keep build concurrency at 1.**
- **Private APIs** (listed above) can break on any OS update. The kit is `#if DEBUG && os(iOS)` only.
- **Tests in the repo** (`Tests/SimlessTests`, 49 XCTest methods) are pure-logic tests: patch scoping, previews generation, act parsing, render checks, sharding, slot prep, xctestrun parsing. End-to-end coverage is the demo app run in CI (`.github/workflows/ci.yml`).

## License notes
- Core (CLI, Runtime, Agent, docs): **Apache-2.0**, © 2026 Abacus.AI, Inc. There is a `NOTICE` file. If loupe copies or ports code, it must keep the license and NOTICE attribution and mark modified files (Apache-2.0 §4). There is no copyleft, so it can mix with any loupe license.
- `Templates/` (`SimlessKit.swift`, `SimlessFixtures.swift`, `SKILL.md`, `XCUI/SimlessXCUI.swift`): **MIT-0** (`LICENSES/MIT-0.txt`), so they can be copied into loupe or user apps with no attribution requirement.
- The README credits KIF's approach for `_AXSSetAutomationEnabled`; that is an idea, not copied code as far as I saw.

## What loupe should take or change

**Take (proven, high-value):**
1. **Native mode as-is.** Build the device slice unsigned → APFS clone → retag `LC_BUILD_VERSION` 2→6 (+`minos`, `vtool` fallback, iOSSupport rpath) → bundle id per slot + `LSUIElement`/`LSBackgroundOnly` + `UIDeviceFamily` += 2 → ad hoc inside-out codesign → `posix_spawn` with an injected runtime. `MachO.swift` is ~180 dependency-free lines. Port it, or reimplement with attribution.
2. **The runtime-injection split.** Everything that needn't be in the app's module goes in an injected, retagged dylib built once per Xcode. Take the interposers (`confstr`, `SecItem*`, the CoreText text-style pair), the `isiOSAppOnMac` swizzle, headless window suppression, the network and permission guards, App Nap off, and `RLIMIT_NOFILE`.
3. **Text-first output**: compact a11y tree lines (`role "label" = value #id @x,y w×h`), traits echo, deterministic issue checks, a PNG only on request, `--json` with diagnostics and a "host is current" id. This is ideal for agents.
4. **The settle logic** (`ScreenUpdates` + re-read until stable) and **crash handling** (read `.ips`, relaunch, retry, report frames).
5. **The shadow-module reload** over `@_dynamicReplacement` for SwiftUI `body` (the opaque-type finding is important). Keep the per-declaration diff against build-time source clones, the stale-fixture reporting, the blanking of unpatched declarations, and module-map/`-I` reconstruction.
6. **`#Preview` → fixture generation** (zero-effort fixtures) and the `root` fixture.
7. **Ops discipline**: per-worktree slots, flock-based state, idle exit, GC of gone worktrees, disk caps, the `SIMLESS` compile condition.

**Change or generalize:**
1. **Remove the in-app kit requirement.**
   - Today the kit must be compiled into the app only because `SimlessRegistry`/`simlessFixtures` live in the app module.
   - loupe can put the render server and registry in the injected runtime, and compile fixtures and previews into a loupe-generated dylib that `@testable import`s the app, as previews already are.
   - The runtime can start its server on `UIApplicationDidFinishLaunchingNotification`.
   - Result: no source edits and no hook; this works for UIKit `AppDelegate` apps, SwiftUI apps and xcodegen/Tuist alike.
   - Keep an optional opt-in kit only for an app-side `isActive` guard (or expose it via an env var: `LOUPE_HOST=1`).
2. **UIKit as a first-class fixture.**
   - Accept `UIViewController`/`UIView`/storyboard-ID fixtures directly: set `window.rootViewController`, apply `traitOverrides` and `additionalSafeAreaInsets` to that VC (iOS 17+), and wrap in a `UINavigationController` on request.
   - Discover UIKit previews (`#Preview { UIViewController }` already works) and optionally `@objc` factory methods by naming convention.
   - Make PatchScope's view detection consider UIKit subclasses and `loadView`/`viewDidLoad` code as view-building.
3. **Project types.**
   - `.xcworkspace`: pass `-workspace` with the scheme; find the app target via `-showBuildSettings`, not pbxproj parsing (still useful for synchronized folders).
   - Tuist/XcodeGen: run the generator first, or read its manifest.
   - **SwiftPM-only / module-level preview**: build a package library for `generic/platform=iOS` and render it in a **generic loupe host app** (a prebuilt stub `.app` + runtime, retagged). It `dlopen`s a fixtures dylib linking the module. This also lets agents render a feature module without building the whole app.
4. **iPad and devices.**
   - The Mac process is natively iPad-idiom, so iPad canvases are actually the high-fidelity case. Add iPad sizes (mini/11"/13") and **landscape** for both, with `verticalSizeClass` compact for phone landscape.
   - Add Split View and Slide Over widths (compact width on iPad), and a device table that isn't hard-coded in the CLI.
   - Keep the idiom-phone opt-in with the Stepper probe.
5. **Reload robustness.**
   - Use **SwiftSyntax** (or the compiler's `-dump-parse`) instead of regexes for chunking and identifier graphs.
   - Read the real per-target Swift flags, including `OTHER_SWIFT_FLAGS`, `SWIFT_INCLUDE_PATHS`, macros/plugins (`-load-plugin-executable`) and per-file flags. Possible sources: the `.SwiftFileList`/response files Xcode leaves in `Intermediates.noindex`, or `xcodebuild -showBuildSettings -json` per target **(unsure** which is most reliable on Xcode 26/27).
   - Verify `ENABLE_DEBUG_DYLIB`/`ENABLE_TESTABILITY` up front and fail with a clear message.
   - Consider an InjectionNext-style function-body interposition lane for non-view logic edits (see `vendor/InjectionNext`) as a second tier before a full rebuild.
6. **Transport.**
   - Prefer a **Unix domain socket in the slot dir** (mode 0600) over unauthenticated TCP 127.0.0.1. This avoids port allocation, port races and other local processes reaching `load`.
   - Or add a per-launch token.
   - Keep NDJSON with request ids for idempotent retries (their socket-loss finding).
7. **16 GB friendliness.**
   - Default to one full build machine-wide and pass `-jobs 4` to xcodebuild.
   - Make test-host prewarm opt-in: `up` prewarms test hosts and package test builds by default, which is heavy.
   - Put DerivedData and the CAS under a configurable root with a smaller default cap.
   - Expose `--no-tests` as the default for render-only use.
8. **Agent integration.** Ship an MCP server (render/act/reload/tree as tools) besides the CLI. Make the skill generic across Claude Code, Codex, Cursor and Antigravity (AGENTS.md snippet), not `~/.claude` only.
9. **Fidelity tooling.** Keep `calibrate` as an optional lane and record per-app deltas (row heights, text width) so agents know which differences to ignore. Never auto-boot simulators.
10. **Drop the dfi mode and SimlessAgent entirely.** They need certificates, wildcard profiles and Full Disk Access, and native mode replaces them.
