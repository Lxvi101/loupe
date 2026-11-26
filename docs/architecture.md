# Architecture

This document explains how loupe works and why it is built this way. It summarizes the source studies in
[docs/sources/](sources/README.md); details and file references are there. The plan is in
[design.md](design.md).

## Goals and constraints

- **Fast loop for agents.** Edit → screen as text in about 2 s, so an agent can afford to check every edit.
- **The app's real code.** Real views, real dependencies, real assets; not a reimplementation or a single-file
  preview.
- **No app source edits.** Setup must not touch app code or project files.
- **SwiftUI and UIKit**, iPhone and iPad, `.xcodeproj` and `.xcworkspace`.
- **Shared, memory-tight machines.** One build at a time, `-jobs 4`, small processes, no Simulator during the
  loop, nothing listening on TCP.
- **Works with SIP on** and stock Xcode. No toolchain patching.

## Choosing a render host

Five ways to get iOS pixels and an accessibility tree without a person in the loop:

| Option | How | Fidelity | Cost | Verdict |
|---|---|---|---|---|
| iOS Simulator | build for the Simulator, install, launch, screenshot | reference | ~20 s per check; ~2 GB and ~200 processes per booted Simulator (simless measurement) | final pass only |
| Simulator runtime on the Mac (SimRun) | run Simulator builds as plain macOS processes with a `launchd_sim` stand-in, an in-process CoreAnimation server and FrontBoard shims | near-Simulator: real idiom, iOS fonts, real safe areas | needs **SIP off**; heavy private SPI that changes per runtime | possible opt-in later, never default |
| Catalyst compile (swiftui-render) | compile code for `arm64-apple-ios-macabi` against the macOS SDK's iOSSupport | Catalyst | every dependency needs a macabi slice; swiftui-render takes one file only | rejected for whole apps |
| **Catalyst retag (simless)** | build the normal **iOS device** slice, rewrite each Mach-O's platform to Mac Catalyst, sign ad hoc, launch with an injected runtime | Catalyst, corrected for traits and safe areas | one Debug device build; ~30 MB per host | **default** |
| Interpreter (Kiln) | interpret SwiftUI source at runtime, no compiler | approximate; can't reach compiled app types without a fork | zero compile | later, as "sketch mode" |

loupe picks the **Catalyst retag** because it is the only option that runs the whole real app, with any
dependency that supports iOS devices, with SIP on and public toolchain paths, in one small process.

## 1. Running an iOS build as a Mac process

From `vendor/simless` (`MachO.swift`, `Native.swift`), forked into `Sources/loupe/`:

1. **Build** `xcodebuild build -configuration Debug -destination generic/platform=iOS CODE_SIGNING_ALLOWED=NO`
   with `-jobs 4`, into a DerivedData per worktree.
2. **Clone** the `.app` with an APFS clone (`cp -c`), so a slot costs almost no disk.
3. **Info.plist:** a bundle id per worktree (`<id>.loupe<N>`, because macOS runs one instance per bundle id),
   `LSUIElement` and `LSBackgroundOnly` (no Dock icon, no focus), and `UIDeviceFamily` += 2 so iPhone-only apps
   start with a sane idiom.
4. **Retag** every Mach-O: `LC_BUILD_VERSION.platform` 2 (iOS) → 6 (Mac Catalyst), `minos` raised to 14.0;
   old `LC_VERSION_MIN_IPHONEOS` commands go through `vtool`. Add the rpath `/System/iOSSupport/usr/lib/swift` when
   a binary needs a Swift library that only exists there.
5. **Sign** ad hoc (`codesign -f -s -`), innermost bundles first. No identity, no profile, no entitlements. Without
   the hardened runtime there is no library validation, so dylib injection works.
6. **Launch** with `posix_spawn` (`setsid`), a private `HOME`/`TMPDIR` inside the slot, and
   `DYLD_INSERT_LIBRARIES=LoupeRuntime.dylib`.

Why the device slice: iOS device code and Catalyst code are the same arm64 code linked against the same
frameworks (macOS ships them under `/System/iOSSupport`). Only the platform tag decides whether macOS demands a
provisioned "Designed for iPad" install. A *Simulator* build retagged the same way fails at launch, so it has to
be the device slice. Every image loaded into the process needs the tag, which is why patches and the runtime are
retagged too.

## 2. The injected runtime

`LoupeRuntime.dylib` (sources in `Runtime/`, built once per Xcode version, retagged and signed) is loaded into
the app by dyld before `main`. It does everything that would otherwise need code in the app:

- **Headless app:** activation policy "prohibited", windows hidden and transparent, ordering calls turned into
  no-ops, AppKit menus suppressed (their tracking loops block the main thread), App Nap off.
- **Sandbox-like isolation without a sandbox:** `confstr` interposed so `NSTemporaryDirectory` points into the
  slot; `SecItem*` interposed onto a per-slot file keychain (generic and internet passwords);
  `UserDefaults(suiteName:)` renamed per slot; app-group containers redirected; `isiOSAppOnMac` forced true.
- **Guards:** `URLSession` blocked by a URL protocol registered first (real app startup otherwise makes production
  calls); permission requests denied without dialogs.
- **Dynamic Type:** two CoreText functions interposed, because the iOS-on-Mac text-style table has one size per
  style and text would not scale.
- **Input:** synthesized `UITouch`/IOHID events and `accessibilityActivate()` for `loupe act`.
- **Render server and fixture registry** (loupe's change from simless): simless compiles its server into the app
  target and needs a hook in `App.init`. loupe puts the server in the runtime and starts it on
  `UIApplicationDidFinishLaunchingNotification`, so it works for SwiftUI `App` and UIKit `AppDelegate` apps alike
  without source edits. The host sets `LOUPE_HOST=1` so app code can skip setup that makes no sense headless.
- **Transport:** newline-delimited JSON over a **Unix domain socket with 0600 permissions** in the slot, instead of
  simless's unauthenticated TCP on 127.0.0.1. No port allocation, and other local users or processes can't send
  `load` commands. Request ids make retries idempotent.

## 3. Mounting a screen: traits and safe areas

A hidden Catalyst process has no `UIWindowScene` (there is no window server scene for it), so the runtime creates
a **sceneless `UIWindow(frame:)`** sized to the device canvas. It lays out, draws and vends accessibility without
a scene. Each fixture is mounted as the window's root view controller:

- SwiftUI fixtures in a `UIHostingController`; UIKit fixtures as returned.
- `traitOverrides`: horizontal size class (compact below 600 pt, regular above), vertical size class (compact for
  phone landscape), `displayScale = 2` (the hidden window may sit on a 1× display), `preferredContentSizeCategory`
  for `--text-size`, `overrideUserInterfaceStyle` for `--dark`.
- `additionalSafeAreaInsets` with the device's notch and home-indicator insets, since the Mac window has none.
- Tint set to the app's accent color, switches to iOS green, so system colors don't follow the Mac.

Device canvases (points): `iphone` 402×874 (safe 62/34), `iphone-small` 375×667 (20/0), `iphone-max` 440×956
(62/34), `ipad` 820×1180 (24/20), each also in landscape. The traits actually applied are echoed with every render.

**Idiom.** A Catalyst process is natively iPad-idiom, which makes iPad canvases the highest-fidelity case.
Phone canvases get phone size classes and safe areas but keep the iPad idiom by default, because forcing
`userInterfaceIdiom = .phone` crashes SwiftUI's `Stepper` on the Mac (simless found this). The runtime avoids
other idiom-mismatch traps (a parent's idiom is kept for child trait overrides; `UIDevice.model` is swizzled).
`UIDevice.current.userInterfaceIdiom` stays `.pad`; that is the main behavioral difference agents must know.

**Settling.** Nothing drives screen updates for a sceneless window, so views SwiftUI inserts later (a `List`
after `.task`) are not committed by themselves. The renderer forces a commit with
`snapshotView(afterScreenUpdates: true)` only when needed (a view without a window, a collection view with
uncommitted updates), and re-reads the tree until it stops changing, for up to about 1 s.

## 4. The accessibility tree, in process

SwiftUI exposes no accessibility tree unless an assistive client is attached. The runtime enables automation
in-process with `_AXSSetAutomationEnabled(true)` from `libAccessibility.dylib` (the technique KIF uses), then walks
the tree the way VoiceOver does: `isAccessibilityElement` leaves, otherwise `accessibilityElements`, then
`accessibilityElementCount`/`ElementAt`, then subviews. Identifiers are read through KVC, because SwiftUI's
elements don't conform to `UIAccessibilityIdentification`. Roles come from traits.

Text output is one line per element: `role "label" = value #id @x,y w×h`. Automatic checks run on the tree:
unlabeled controls, fields without label or placeholder, zero size, clipping at the edges, tap targets under
44 pt, duplicate text, overlapping controls. A PNG (`drawHierarchy` into a 2× `UIGraphicsImageRenderer`) is made
only on request, because images cost an agent far more context than text.

For the Simulator pass the tree has to come from outside the app process instead: host-side
`AXPTranslator` bridged to the Simulator's accessibility XPC (baguette, serve-sim) or an XCTest snapshot
(agent-device). See section 7.

## 5. Patch reload: shadow modules

`loupe reload` (simless's design, forked):

1. Diff the sources against APFS clones taken at build time, declaration by declaration.
2. Scope: the changed declarations, plus every view on the path from a fixture to the edit. Fixtures that reach
   the edit but weren't rendered are reported as stale.
3. Copy the involved files into a fresh module. Unpatched declarations in those files are blanked (line numbers
   kept), so they resolve to the app's copies and don't cause "ambiguous use" errors. Each file gets
   `@testable import <App>` prepended.
4. Compile with the app's Swift settings: `swiftc -emit-library -target arm64-apple-ios<ver> -sdk iphoneos -Onone
   -Xlinker -undefined -Xlinker dynamic_lookup`, plus the build's module maps and include paths.
5. Retag, sign ad hoc, copy into the slot, `dlopen` in the host, rebuild the fixture registry from the patch's copy
   of `loupeFixtures`, render.

The patch **shadows** the edited types instead of replacing code in place. Only code reached through the fixture
registry sees the edit; that is all a render needs. Unresolved symbols bind at `dlopen` time against the app image,
which relies on Xcode's Debug defaults `ENABLE_DEBUG_DYLIB` and `ENABLE_TESTABILITY` (`loupe doctor` checks them).

Why not `@_dynamicReplacement` or interposing for views: changing a SwiftUI `body` changes its opaque
`some View` type, but conformance witnesses keep reading the old type's layout, which crashes or draws garbage.
A shadow module has no such problem.

A patch can't express everything. loupe falls back to a full build when an extension of an external type
changes, a non-private top-level function or variable changes, more than 40 files would be patched, or the
involved modules disagree on Swift version or concurrency settings.

## 6. Live hot reload: InjectionNext-style interposing (v0.2)

For the running app in the Simulator, shadowing isn't enough: existing objects must run the new code. That is
what InjectionNext, HotReloading and Inject do:

- The app is linked with `-Xlinker -interposable`, so even calls inside one image go through writable symbol
  pointers.
- One changed file is recompiled with the exact frontend command the build used (`swift-frontend -c -filelist …
  -primary-file <file>`), linked with `clang -dylib -undefined dynamic_lookup`, and sent to an in-app client.
- The client `dlopen`s it, rebinds every call site with fishhook (`rebind_symbols_image`), patches Swift class
  vtables and swizzles Objective-C methods, then calls `injected()` on live instances and posts
  `INJECTION_BUNDLE_NOTIFICATION`. Inject's `@ObserveInjection` and `.enableInjection()` make SwiftUI re-evaluate
  `body` and erase its type.
- It can change function, method and accessor bodies. It can't change stored-property layout, the vtable shape of
  non-final classes, or signatures.

loupe's plan is a **headless driver** for the unmodified InjectionNext SPM client: a ~150-line server speaking
protocol v4001 (int32 and length-prefixed strings; `load`, `screenshot`), compile commands captured from loupe's own
`xcodebuild` (`EMIT_FRONTEND_COMMAND_LINES=YES`, compilation cache off), and an explicit
`loupe reload <file>` instead of a file watcher. No InjectionNext.app, no Xcode GUI, no toolchain or project
patching (loupe prints the settings to apply). The same mechanism could later serve as a second tier in the
Catalyst host for logic-only edits that shadow modules can't cover.

## 7. Simulator control for the final pass (v0.2)

Three ways to drive a Simulator appear in the studied tools:

| Path | Used by | Pros | Cons |
|---|---|---|---|
| Host-side Indigo HID via SimulatorKit (`SimDeviceLegacyHIDClient`), framebuffer IOSurface, host `AXPTranslator` | baguette, serve-sim | milliseconds per event, nothing inside the Simulator, a Swift library exists (BaguetteKit) | private and reverse engineered (the two projects disagree on a C signature); Xcode 27's Device Hub can shadow legacy input |
| XCTest runner inside the Simulator | agent-device | robust, unaffected by Device Hub, sees web content | needs an `xcodebuild build-for-testing` of the runner and a long-lived `test-without-building` process; Node daemon |
| AXe CLI per action (idb frameworks) | MobileBuildMCP | simple | process spawn per action; telemetry on by default in MobileBuildMCP |

loupe's choice: **BaguetteKit** (pinned) for input, screenshots and the tree; its own settle detector and element
refs ported from serve-sim's ideas (frames quiet by IOSurface seed, then one tree read; refs retire unless their
identity is unambiguous; every action expires the ref set); real touches at the element's live center by default;
Device Hub shadowing reported as a typed error; **agent-device as an optional fallback** when host input is
shadowed. Builds use a thin `xcodebuild` driver following MobileBuildMCP's argument and log-parsing recipe, with
`-jobs 4` and the machine-wide build lock added. One Simulator, shut down afterwards if loupe booted it.

## 8. Sketch mode (later)

Kiln interprets SwiftUI source at runtime with real controls and real `@State`. Inside the render host it would
see the app's asset catalog and fonts, so throwaway mockups could render with zero compiles. Its engine can't call
compiled app types without a fork (host view, modifier and token registries at its existing `default:` seams), and
it does no type checking, so loupe would label it approximate and require a real compile before a sketch becomes
code.

## Resource and safety model

- One full build at a time per machine (a file lock), `-jobs 4` by default, no test-host prewarm unless asked.
- One host per worktree, about 30 MB; hosts exit after 30 idle minutes.
- APFS clones for slots and source snapshots; caches under `~/Library/Caches/loupe` with a disk cap.
- No TCP listeners; the socket is 0600 in a per-user folder. Patches are loaded only from the host's own slot.
- Hosts run unsandboxed as the user, with network and permission prompts blocked; they are dev tools, not a
  security boundary.
- Private APIs (touch synthesis, accessibility automation, window internals) live in the runtime only and are
  never compiled into the app.

## Known fidelity gaps

From simless's findings, inherited by the Catalyst approach:

- Text renders 2–4% wider; `List` rows about 2 pt taller and `Form` toggle rows about 6 pt taller.
- Process idiom is iPad; `UIDevice.current.userInterfaceIdiom` is `.pad`.
- No scene for fixtures (`UIWindowScene`, `requestGeometryUpdate`, scene-based `openURL`, multi-window).
- No entitlements: iCloud, push, keychain sharing and real app groups are missing; StoreKit products don't load.
- Missing custom fonts fall back to Mac metrics; image decoding and TextKit measuring can differ slightly.
- `WKWebView` and Network.framework traffic is not blocked by the URL protocol guard.

The final Simulator pass exists for exactly these. A planned `calibrate`-style lane can record per-app deltas so
agents know which differences to ignore.
