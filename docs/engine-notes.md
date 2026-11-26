# loupe engine notes (v0.1)

What the engine is, what changed versus simless, how the runtime-hosted render
server works, what is known not to work, and what testing on a real app found.
The README's "How it works" can draw from the first three sections.

## In one paragraph

`loupe up` builds the app's Debug **device** slice (`generic/platform=iOS`,
unsigned, `-jobs 4`, one loupe build per Mac at a time), clones the `.app`
into a per-worktree slot, retags every Mach-O from iOS to Mac Catalyst, signs
it ad hoc and starts the executable as a hidden Mac process with
`LoupeRuntime.dylib` injected (`DYLD_INSERT_LIBRARIES`). The runtime waits for
the app to finish launching, then serves NDJSON on a per-slot Unix domain
socket (mode 0600). Fixtures are compiled from `Loupe/Fixtures.swift` into a
separate dylib (`@testable import <App>`) that the runtime `dlopen`s. A render
mounts a fixture's view controller in a sceneless hidden `UIWindow` with
emulated size classes and safe areas and returns the accessibility tree (and a
PNG on request). `loupe reload` compiles the edited declarations plus the views
between a fixture and the edit, together with the fixtures file, into a patch
dylib that replaces the fixtures layer (~1–4 s). No file of the app changes.

## What changed versus simless (fork of simless 0.7.4, c827034)

| Area | simless | loupe |
|---|---|---|
| App changes | `SimlessKit.swift` + fixtures copied into the app target, `SimlessHost.startIfRequested()` hook in `App.init` (SwiftUI `@main App` only) | none. `loupe init` writes `.loupe.json` and `Loupe/Fixtures.swift`, outside the app target |
| Render server | in the app (SimlessKit, `NWListener` TCP 127.0.0.1:port) | in the injected runtime (`Runtime/RenderHost.swift`, ported from SimlessKit), on a Unix socket |
| Startup | the hook, called from `App.init` | runtime constructor observes `UIApplicationDidFinishLaunchingNotification` (fallback after 15 s) |
| Fixtures | `SimlessRegistry.add(View)`, compiled into the app | `LoupeRegistry.add` for SwiftUI views, `UIViewController`s and `UIView`s, compiled into a fixtures dylib |
| Transport | unauthenticated TCP on 127.0.0.1, ports 47800–65000 | `~/Library/Caches/loupe/sock/<hash>.sock`, socket 0600 in a 0700 folder (only this user's processes can connect; no ports) |
| Projects | `.xcodeproj` only | `.xcodeproj` or `.xcworkspace` (`-workspace` + scheme; app target from `-showBuildSettings`) |
| Devices | iphone, iphone-small, iphone-max, ipad, portrait | same plus `--landscape` (phone: compact height, side safe areas; Max sizes regular width) |
| Build | `build-for-testing`, no `-jobs`, `cores/5` build tokens | `build`, `-jobs 4` (`LOUPE_JOBS` / `jobs`), one build per Mac via `flock(2)` on `~/Library/Caches/loupe/build.lock` |
| Tests | prewarmed test hosts, package test builds, XCUITest shim, `simless test`, `calibrate` | removed in v0.1 (not in loupe's CLI; avoids the heavy prewarm) |
| Install modes | native + legacy `dfi` (signed Designed-for-iPad installs, SimlessAgent with Full Disk Access) | native only |
| Skill | symlinks `Templates/SKILL.md` into `~/.claude/skills` | `loupe skill install` runs `scripts/install-skills.sh` (Claude Code, Codex, Cursor, Antigravity, Gemini CLI) |

Renames: CLI `loupe`, `LoupeRuntime.dylib`, `.loupe.json`,
`~/Library/Caches/loupe/{work,slots,sock,runtime,locks,CompilationCache}`,
slot ids `<bundle id>.loupeN`, env vars `LOUPE_*`, compile condition `LOUPE`
(app build) and `LOUPE_FIXTURES` (fixture/patch dylibs only), log prefixes
`loupe-runtime:`, `loupe-network:`, `loupe-crash-frame:`.

Files: `Sources/loupe/` (CLI), `Runtime/` (injected dylib, built with `swiftc`
for `arm64-apple-ios17.0` on first use, then retagged and ad hoc signed; cached
per loupe/Xcode in `~/Library/Caches/loupe/runtime/`), `Templates/Fixtures.swift`,
`Tests/LoupeTests/` (35 logic tests), `Examples/LoupeDemo/` (SwiftUI screens
plus one UIKit screen, `OrderViewController`).

## How the runtime-hosted server works

1. **Constructor** (`interpose.c` → `loupe_runtime_start`, before the app's
   `main`): native-host interposers (`confstr` tmp/cache dirs, `SecItem*` file
   keychain, `isiOSAppOnMac`, scoped preference suites), network guard,
   permission auto-deny, original bundle ids, app-group redirect, idiom fixes,
   `Headless.install()` (window ordering no-ops as soon as AppKit loads), App
   Nap off, crash-frame handler, then `RenderHost.install(socket:)`.
2. **Start**: on `UIApplicationDidFinishLaunchingNotification`, the next
   main-queue turn creates the sceneless render window (`UIWindow(frame:)`,
   legal here because the runtime isn't part of the app's build), turns on
   in-process accessibility (`_AXSSetAutomationEnabled`) and starts listening.
   This works for SwiftUI `App`s and UIKit `AppDelegate`/`SceneDelegate` apps
   alike, because both post the notification. The app's own scene still
   connects and draws into a hidden window, as in simless.
3. **Socket**: `Server` binds `LOUPE_SOCKET` with `umask(0177)` then `chmod
   0600`, in a folder created 0700, and keeps simless's re-listen logic (a
   directly launched app closes inherited descriptor numbers while it starts).
   One thread per connection; each request is answered before the next line is
   read, so replies stay in order. Render commands run on the main queue,
   `ui.*` commands as run-loop blocks (as in simless).
4. **Fixture layers**: every fixtures, previews or patch dylib embeds its own
   copy of `LoupeRegistry` (source in `Patch.registry`) and exports two C
   functions: `loupe_fixtures_list() -> Int` (a retained `NSArray` of
   `[name, kind]`) and `loupe_fixtures_make(name, textSize) -> Int` (a retained
   `UIViewController`). Only `Int`s and C strings cross the boundary, so the
   generated code compiles under Swift 6 with any default isolation. SwiftUI
   views are wrapped in a `UIHostingController` inside the dylib (with
   `.dynamicTypeSize` for `--text-size`); UIKit view controllers are used as
   they are; a `UIView` is put in a plain controller. The runtime keeps two
   layers: previews (from `#Preview` blocks, loaded once) underneath, fixtures
   on top; a patch replaces only the fixtures layer.
5. **Load**: the CLI copies a dylib into the host's tmp (which `confstr` points
   into the slot) and sends `{"cmd":"load","file":…,"layer":…,"generation":n}`;
   the runtime refuses quarantined files and names outside tmp, `dlopen`s with
   `RTLD_NOW|RTLD_LOCAL`, reads the listing, then unlinks the file. Undefined
   symbols resolve against the app's image (`-undefined dynamic_lookup`; with
   Xcode's default `ENABLE_DEBUG_DYLIB` that is `App.debug.dylib`).
6. **Mount**: the fixture's controller gets `traitOverrides` (display scale 2,
   size classes from the canvas, content size category, `activeAppearance =
   .active`, optional phone idiom), `additionalSafeAreaInsets` for the emulated
   device (all four edges, for landscape), and becomes the render window's root.
   `UIDevice.model` follows the canvas per render. The rest (settling, tree
   walk, PNG via `drawHierarchy`, issue checks, crash handling) is simless's.

Apps can tell they run in a loupe host from `LOUPE_HOST=1` in the environment
(no app edit needed to start one). Code compiled for loupe sees the `LOUPE`
compilation condition.

## CLI surface (as implemented)

```
loupe init [--project P | --workspace W] [--scheme S] [--fixtures F] [--source-dir D] [--force]
loupe doctor [--json]
loupe up [--json]
loupe render <fixture|all> [--device iphone|iphone-small|iphone-max|ipad] [--landscape] [--dark] [--matrix]
             [--png <file|dir/>] [--json] [--locale <lang>] [--text-size xs…xxxl|ax1…ax5] [--idiom phone]
             [--network replay|record|allow|block] [--settle finish|off|<ms>] [--frames <ms,ms,…>]
loupe reload [files...] [--render <fixture|all>] [--no-fallback] [--dry-run] [--json] (+ render's options)
loupe act <fixture> <step>...   tap X | type X "text" | swipe up|down|left|right [on X] | longpress X | wait <ms>
                                (+ render's options except --frames)
loupe list [--json]
loupe status [--json]
loupe down [--all]
loupe clean [--all]
loupe sim status|boot|shutdown|reset
loupe calibrate [fixture...] [--update] [--probes] [--ios-style on|off] [--png dir] [--json]
loupe skill install [--all|--claude|--codex|--cursor|--agy] [--project DIR] [--dry-run]
loupe version
--backend sim|mac   (any command)
--ios-style on|off  (Mac backend; default on)
--color-space srgb|p3  (PNGs; default srgb)
-v, --verbose
```

`.loupe.json`: `project` or `workspace`, `scheme`, `appTarget`, `sourceDirs`,
`fixtures` (default `Loupe/Fixtures.swift`), `device`, and optional `jobs`,
`hostIdleMinutes`, `diskLimitGB`, `packages`, `idiom`, `checks`, `hide`,
`embeddedBundles`, `settle` (`"finish"` default, `"off"`, or extra ms),
`network` (`"replay"` default, `"record"`, `"allow"`, `"block"`, or
`{"mode", "allow": [hosts], "stub": {glob: file}}`), `locale`, `region`,
`isolate`, `previews`, `storekit` (accepted, not supported; `up` says why),
`backend` (`"sim"` default with a simulator runtime, or `"mac"`), `simIdleMinutes`,
`iosStyle` (default true).
Env: `LOUPE_JOBS`, `LOUPE_NETWORK=<mode>`, `LOUPE_PERMISSIONS=ask`,
`LOUPE_DYNAMIC_TYPE=0`, `LOUPE_HOST_IDLE_MINUTES`, `LOUPE_DISK_LIMIT_GB`,
`LOUPE_ISOLATE=1`, `LOUPE_ROOT`, `LOUPE_CACHE`, `LOUPE_HOME`, `LOUPE_TOUCH_DEBUG=1`,
`LOUPE_BACKEND`, `LOUPE_SIM_IDLE_MINUTES`, `LOUPE_IOS_STYLE_PARTS`, `LOUPE_FRAMES_REALTIME=1`.

## Round 2: language, network, animations, scale, CoreText ABI

### Language

- The host's language is `--locale`, else `.loupe.json` `locale`, else the
  app's development region (`CFBundleDevelopmentRegion` of the built
  Info.plist, falling back to `DEVELOPMENT_LANGUAGE`, then `en`), captured at
  `up` into the build's settings. `region` adds `-AppleLocale <lang>_<REGION>`
  when the locale has no region of its own.
- A slot now has one host per language (`SlotRecord.host(locale)`): its own
  socket (the hash includes the language), home (`home-<lang>`), log
  (`host-<lang>.log`) and pid file (`slots/<id>/hosts/<lang>.pid`, with a
  `.used` stamp touched by every render). At most two run per slot: starting
  a third stops the least recently used. The default language's host idles
  out after `hostIdleMinutes` (30), others after 10 minutes. A patch is loaded
  into every running host of the slot. `loupe down` and `up` stop them all.
- Measured on the demo: first `--locale de` 1.0–1.2 s (host start), then
  alternating `en`/`de` 0.08–0.11 s per render (no relaunch).

### Network policy (Runtime/Network.swift)

- `LoupeURLProtocol` is registered globally (URLSession.shared, AsyncImage,
  NSURLConnection) and put first in every new default/ephemeral
  configuration (Nuke, Alamofire, own sessions). Modes: `replay` (default)
  serves recordings, a miss fails at once with `notConnectedToInternet` and
  becomes an issue; `record` always goes live (through a session without the
  protocol) and saves; `allow` goes live without saving; `block` is simless's
  behaviour (loopback live). `allow` hosts in the config always go live;
  stubs are always served. WebSockets are live in record/allow, blocked
  otherwise.
- The CLI sends the mode with every render/tree request (`"network"`), and
  the runtime resets its event list there, so `--network` never relaunches the
  host and each render reports only its own requests (`network (replay):
  replayed 2`; misses and blocks as issues).
- Recordings: `Loupe/Network/<host>/<METHOD>-<path>-<hash12>.json` plus
  `….body.<json|png|jpg|gif|webp|svg|html|txt|bin>`. The hash covers method,
  normalized URL (lowercased scheme/host, default port dropped, query items
  sorted, fragment dropped) and the SHA-256 of the request body (also read
  from `httpBodyStream`). Metadata is pretty-printed JSON: request method,
  URL, headers (Authorization, Cookie, Set-Cookie, Proxy-Authorization,
  X-API-Key redacted), small text bodies, response status and headers
  (Content-Encoding/Length dropped; the body is stored decoded).
- Verified on the demo against a local `python3 -m http.server` on
  127.0.0.1:8765: replay without recordings → two issues (JSON and the
  AsyncImage PNG); `--network record` → both saved (4 files); server stopped,
  replay → list and image rendered from the files.
- Not covered: WKWebView, Network.framework, non-Foundation clients (Convex's
  a Rust core in the test app), `URLSession` background sessions. In `record` mode
  the host writes into the worktree, so `isolate: true` blocks recording.

### StoreKit: not feasible in v0.1

`storekit: "…storekit"` was implemented as an `SKTestSession` started in the
host, using Xcode's iOS `StoreKitTest.framework` retagged for Catalyst (the
macOS copy is macOS-only and can't load into a Catalyst process). The class
loads, but `-[SKTestSession initWithContentsOfURL:error:]` reads the bundle id
through `XCTestConfiguration` (soft-linked XCTest; it aborted in
`__getXCTestConfigurationClass_block_invoke` with `__stack_chk_fail`) and needs
Xcode's StoreKit test daemon, which logged "Connection to daemon invalidated".
A host isn't an XCTest run and has no daemon connection, so the code was
removed; the key is accepted and `up` prints why StoreKit returns no products.
A fixture that needs products should get them injected (a protocol over
`Product` / a fake store).

### Animations (`settle`, `--frames`)

- `settle: finish` (default): `UIView.setAnimationsEnabled(false)` while the
  fixture is built and mounted; SwiftUI fixtures get a root
  `.transaction { $0.animation = nil; $0.disablesAnimations = true }`
  (passed to the fixtures dylib as `animations=off`); the render window's
  layer runs at speed 50; then frames until no finite layer animation is
  inside its (fast-forwarded) duration and two passes in a row give the same
  presentation geometry/opacity/transform for every layer (repeating
  animations such as spinners are ambient and skipped), capped at 1.5 s
  ("still animating after 1.5 s (layer key)" becomes an issue). `--settle
  <ms>` then waits that long more; `--settle off` is simless's behaviour.
- Demo results: `Motion` (onAppear `withAnimation(.spring(0.8 s))` scale +
  fade) renders its end state in 58–250 ms (with `--settle off` the card was
  caught at 80×80 instead of 200×200); with a 3 s ease-in-out the end state
  still came at once (the root transaction wrapper did catch this
  onAppear-driven animation); `Toast` (UIKit, `UIView.animate` 1 s in
  `viewDidAppear`) renders its end state in 124 ms.
- `--frames 0,100,200,400`: real-speed animations, no wrapper; PNGs at those
  times after mount (drawn with `drawHierarchy`; animated Core Animation
  properties are copied from the presentation layers onto the model for the
  drawing, then restored), the tree of the last frame. Frames land within a
  few ms of the asked time (`actualMs` in `--json`). SwiftUI motion shows
  frame by frame (Motion: empty, small and faded, mid, full).
- (Round 4 replaced this with frozen-time frames that capture UIKit motion
  too; see above.)
- `act` keeps animations at real speed (it waits for idle as before).

### Device scale

Canvases carry their device's native scale, checked against Xcode's
device-type profiles (`capabilities.plist` `main-screen-scale/width/height`):
iphone 3× (1206×2622), iphone-max 3× (1320×2868), iphone-small 2× (750×1334),
ipad 2× (1640×2360). The scale goes into the request; the runtime sets
`displayScale` on the controller and the window and renders PNGs and frames at
it. The render header now reads `idiom pad (device pad, window pad) · scale
3×`, the `png:` line gives the pixel size (and warns when `drawHierarchy`
returns NO), and `--json` has `traits.windowIdiom`, `traits.scale` and
`capture {drawHierarchy, scale, pixels}`.

### CoreText interposer ABI

`CTFontDescriptorGetTextStyleSize` keeps x3 and x4 for two `double *` outputs
on this macOS (see docs/research/fidelity-astra.md §3). `Runtime/interpose.c`
now declares and forwards both instead of relying on the `-O2` tail call to
leave x4 alone. At host start the runtime probes `UIFont.preferredFont(
forTextStyle: .body)` at Large and AX5; if it doesn't see 17 and 53 pt it
turns the hook off (`loupe_dynamic_type_set(0)`), logs a warning, and `up` and
`doctor` report it (`✓ Dynamic Type hook in the running host: on, body 17/53
pt at Large/AX5` here). A demo label with `adjustsFontForContentSizeCategory`
grew from 26 to 66 pt tall at `--text-size ax5`.

## Round 4: `--frames` on frozen time, the iOS style pack, `loupe calibrate`

### `--frames` for every kind of animation

Frames no longer race the real clock:

- From mount, the fixture window's layer runs at `speed = 0` with
  `timeOffset` = the real media time of mount, and `CACurrentMediaTime`
  (interposed in `Runtime/clock.c`) stands still at that time. Each frame sets
  `timeOffset` and the clock to exactly start + t, runs two or three run-loop
  turns, commits, and draws. A frame lands on its time however long drawing
  takes (`actualMs` = `ms`).
- UIKit starts animations in `viewDidAppear`, which UIKit never sent to
  windows nobody shows (the Mac's sceneless window, the headless simulator's):
  the root was left in appear state 1. Mounts now finish the transition
  (`_setViewAppearState:2`, falling back to `viewDidAppear`), on both backends
  and for every render, so screens that load or animate in `viewDidAppear`
  behave as on a device.
- SwiftUI dates an animation's start by a later update than mount, so its
  time zero is found by stepping the frozen clock a frame at a time until a
  quarter-scale drawing of the screen changes.
- Windows: UIKit frames on the Mac use a window in the app's hidden scene (the
  sceneless one has no Core Animation context, so UIKit animations finished at
  once); SwiftUI frames use a sceneless window on both backends (in the
  simulator SwiftUI's animations stand still in a window of the app's scene).
  Animated Core Animation properties are copied from the presentation layers
  to the model for the drawing, then restored.
- Measured on the demo (`--frames 0,100,200,300,450,600,900`):
  - Toast (UIKit `UIView.animate` spring, damping 0.45, slides 60 pt): banner
    top on the Mac 770, 753, 767, 771, 767, 768 pt; in the simulator 782, 756,
    765, 770, 768, 768 pt (rest 768). Both show the overshoot (753/756) and the
    settle; the start of the motion differs by about one frame between them.
  - Motion (SwiftUI spring with bounce 0.3, scale 0.4→1): card width on the
    Mac 334, 466, 556, 612, 618, 602 px at 100–900 ms; in the simulator
    ~1 (barely visible), 464, 562, 610, 614, 602 px (rest 600 px, 200 pt). Both
    overshoot at 450–600 ms.
  - Strips: /tmp/loupe-style/frames/{toast,motion}-both.png at the time of
    writing (regenerated in round 4b from sRGB files).
- Cost: ~1–2.7 s for 7 frames once the host is up. `LOUPE_FRAMES_REALTIME=1`
  takes frames on the real clock (the old behaviour).
- Fixed on the way: the CLI scanned every reply buffer for the newline from
  the start on each read (quadratic; a 3 MB frames reply took seconds).
- Mac limitation that remains: a fixture that mixes UIKit animations with
  SwiftUI animations uses one window, chosen by the fixture's kind (UIKit
  controller → scene window, SwiftUI view → sceneless), so the other kind's
  motion can be off on the Mac (in the simulator both work in their windows the
  same way).

### Round 4b: one colour space for every PNG; frames made deterministic

- **Colour space.** The simulator draws in Display P3 and its PNGs were tagged
  P3 (systemRed pixel 235,75,70); the Mac's were sRGB. Every PNG loupe writes
  (renders, `--frames`, `act`, calibrate) is now colour-matched into sRGB and
  tagged sRGB (out-of-gamut P3 clipped): systemRed is 255,56,60 in the
  simulator's PNG and 255,55,60 in the Mac's; systemBlue 0,136,255 in both.
  `--color-space p3` writes Display P3 instead. `loupe calibrate`'s diff draws
  both images into an sRGB bitmap before comparing, which colour-matches by the
  embedded profiles; its numbers came out identical with the normalized files,
  so the earlier table was already comparing in one space.
- **Colour table.** `Styles/ios-27.0.json` comes from resolved UIColor
  components (`resolvedColor(with:)`, converted to extended sRGB), not from
  pixels; a regeneration gave identical values (systemRed light 1, 0.2196,
  0.2353 = #FF383C). The style pack's accent (systemBlue) and switch green
  match the simulator.
- **Frames: UIKit opacity and timing.** The Mac's Toast looked opaque at
  100 ms where the simulator's was fading in. Opacity animations weren't
  dropped (the presentation opacity was 0.76 at 100 ms); the drawing was off.
  Drawing a UIKit frame through the window reached a render server that dated
  the animations its own way, so frames depended on how many frames came
  before. UIKit frames are now drawn in-process from the layer tree
  (`CALayer.render(in:)`) with the presentation values on the model, and time
  zero is the earliest Core Animation `beginTime` under the window. Result,
  identical on both backends and whatever the first requested frame: Toast
  banner top 782.3/782.7, 756, 764.7, 770.3, 767.7, 768.3 pt and opacity 0.76,
  1, 1, 0.97, 1, 1 at 100–900 ms (Mac/simulator).
- **Frames: SwiftUI.** SwiftUI's start is still found by stepping the frozen
  clock until the screen moves twice in a row. Frames agree between backends
  (Motion card 334/338, 462/460, 552/561 px at 100, 200, 300 ms); asking for
  a frame at 0 shifts the rest by about one frame (16 ms), since SwiftUI's
  time can't be rewound after the search.
- Limitation: UIKit frames drawn with `render(in:)` leave out SwiftUI content
  hosted inside a UIKit screen.

### iOS style pack for the Mac backend (default; `--ios-style off`)

- **`loupe calibrate [fixtures…] [--update] [--probes] [--ios-style on|off]
  [--png dir] [--json]`** renders each fixture on both backends (through child
  `loupe render … --json --png` processes, each backend with its own host) and
  reports per screen: elements matched by role and label, the mean |Δ| of
  their x/y/w/h (pt), unmatched elements, the mean absolute channel difference
  of the PNGs (0–255) and the share of pixels off by more than 24. Defaults:
  the six built-in probes plus the app's fixtures.
- **Probes** (`Runtime/Probes.swift`, in every host, rendered by name, left
  out of `render all`): `loupe.probe.colors` (every system colour as a
  swatch), `.text` (all text styles), `.table` (UIKit inset-grouped table with
  value cells under a large title), `.form` (SwiftUI Form: toggles, picker,
  labeled content, link, destructive button), `.list` (SwiftUI List), `.controls`
  (UIKit switch, segmented control, button configurations, slider, field).
- **Colours.** `calibrate --update` asks the simulator host (`{"cmd":
  "colors"}`) to resolve 39 UIColor class colours (system*, systemGray*,
  label*, fill*, placeholderText, link, separators, backgrounds and grouped
  backgrounds, lightText/darkText, tintColor) for light/dark × base/elevated ×
  normal/high contrast in extended sRGB, and writes
  `Styles/ios-<iOS version>.json` (here `ios-27.0.json`, 39 × 8). The Mac
  runtime replaces each `+[UIColor xxxColor]` getter with a dynamic colour
  resolving through the table (tintColor stays as UIKit resolves it: it follows
  each view's tint). The render window's default tint and UISwitch's on-tint
  become iOS's systemBlue and systemGreen. SwiftUI's `Form`/`List` backgrounds
  and fills follow (they resolve through UIKit on Catalyst); SwiftUI `Color.blue`
  etc. weren't separately verified.
- **Text.** Font smoothing is off for style-pack hosts (`-AppleFontSmoothing 0
  -CGFontRenderingFontSmoothingDisabled YES`): a small gain (probe mean pixel Δ
  4.25 → 4.09). Turning smoothing and subpixel quantization off in UIKit layer
  contexts changed nothing measurable, so it isn't applied. Layers already draw
  at 3× (`contentsScale` 3 on both backends), so softness isn't a backing-scale
  issue; what remains is macOS's CoreText rasterization and its 2–4% wider
  advances (text probe frames Δ 1.24 pt either way).
- **Metrics** (only where calibrate improved, each read from the table's
  `metrics`, measured by `--update` on the simulator):
  `insetGroupedMargin` (20 pt on iOS 27, the Mac uses 16) for inset-grouped
  UITableViews: table probe frames Δ 4.21 → 2.11 pt. Tried and dropped: the
  SwiftUI `defaultMinListRowHeight` (44): no improvement (one row got worse).
  Not fixed: SwiftUI Form toggle rows are 58 pt on the Mac against 52 in the
  simulator (row insets come from SwiftUI's Catalyst list metrics), and
  inset-grouped section headers are 40.3 pt against 38.
- **Large titles.** Not a style part, for both backends: a render now does one
  screen update (a quarter-scale drawing) before reading. On the Mac UIKit
  finished a large-title navigation bar's layout, and the list's top inset under
  it, only when the window drew, so tree-only renders put lists 52 pt high.
- Parts can be measured separately: `LOUPE_IOS_STYLE_PARTS=colors,text,metrics`.
- `loupe calibrate --update` regenerates the table when Xcode or the iOS
  runtime changes; hosts pick the table matching the iPhoneOS SDK version, else
  the newest.

Before (`--ios-style off`) → after (on), mac against sim, demo app and probes
(iphone canvas, 3×):

```
fixture                             frames Δ pt  pixels Δ (0-255)   pixels off %
loupe.probe.colors               0.00 →  0.00     7.19 →  3.02   13.2 →  3.1
loupe.probe.text                 1.24 →  1.24     5.47 →  5.41    3.9 →  3.3
loupe.probe.table                4.21 →  2.11     8.55 →  3.73    3.2 →  2.5
loupe.probe.form                 4.83 →  4.83     9.42 →  4.56    3.3 →  2.8
loupe.probe.list                 1.50 →  1.50     9.89 →  6.80    7.3 →  6.5
loupe.probe.controls             0.21 →  0.21     0.79 →  0.76    0.9 →  0.8
Welcome                          0.05 →  0.05     2.22 →  2.25    2.9 →  2.8
Feed                             2.14 →  2.14    13.10 → 10.38    9.6 →  8.6
Article                          0.13 →  0.13     6.94 →  6.83    9.0 →  8.3
Settings                         5.72 →  5.72    10.14 →  4.95    3.4 →  2.8
Login                            0.10 →  0.10     1.19 →  1.18    1.5 →  1.4
Login.error                      0.12 →  0.12     1.54 →  1.52    2.0 →  1.9
Profile                          0.20 →  0.20     2.59 →  2.54    3.0 →  2.8
Tabs                             2.51 →  2.51    13.40 → 10.68    9.9 →  9.0
Motion                           0.25 →  0.25     0.82 →  0.84    0.9 →  0.9
Toast                            0.00 →  0.00     0.40 →  0.39    0.4 →  0.4
RemoteFeed                       3.23 →  3.23     6.26 →  1.16    1.6 →  1.2
Switch                           0.08 →  0.08     0.14 →  0.14    0.1 →  0.1
Order                            0.43 →  0.43     1.17 →  1.07    1.1 →  0.9
mean (19 screens)                1.42 →  1.31     5.33 →  3.59    4.1 →  3.2
```

Side-by-side PNGs (mac before | mac after | sim) for each screen:
/tmp/loupe-style/<fixture>.png at the time of writing (raw renders in
/tmp/loupe-style/raw).

## Round 3: the Simulator backend (`--backend sim`)

Why: docs/research/fidelity-astra.md shows the Catalyst host runs the Mac's own
control and text implementations; iPhone-exact output needs iOS's frameworks.

### What it does

- `--backend sim|mac` on any command, `"backend"` in `.loupe.json`,
  `LOUPE_BACKEND`. Default: `sim` when an iOS simulator runtime is installed
  (checked once an hour, cached in `~/Library/Caches/loupe/sim-runtime`), else
  `mac`. `mac` stays for many agents side by side, quick layout checks, and
  machines without simulator runtimes.
- **One shared device.** `Simulator.device()` (under the `simctl` lock) uses
  the UDID in `~/Library/Caches/loupe/sim.json` when a device of that UDID named
  "loupe" exists; else adopts a device named exactly "loupe"; else creates it
  once (`simctl create loupe <newest "iPhone NN Pro" type> <newest iOS
  runtime>`; here iPhone 18 Pro, iOS 27.0). It never creates a second device,
  and every simctl call names loupe's UDID: nothing else is booted, shut down,
  erased or installed onto. Before/after the the test app run `simctl list
  devices` was identical (the machine's other booted simulators stayed
  booted; two others stayed shut down).
- **Boot/shutdown.** `simctl boot` + `simctl bootstatus` under the lock
  (headless; Simulator.app is never opened). Every sim command touches
  `sim-used`; a transient `loupe sim watchdog` (spawned detached at boot, one at
  a time via a flock, not a launchd service) shuts the device down after
  `simIdleMinutes` (default 20, `LOUPE_SIM_IDLE_MINUTES`) and exits. Verified
  with a 1-minute timeout.
- **Build/install/launch.** `xcodebuild build -destination "generic/platform=iOS
  Simulator" ARCHS=arm64 -jobs 4` under the build lock, same per-worktree
  DerivedData (products in Debug-iphonesimulator); settings, source snapshots,
  fixtures, previews and patches are kept per backend (`*-sim`). The slot app
  (`slots/<bundle>.loupeN-sim/Sim/App.app`) gets the slot's bundle id, is
  signed ad hoc and installed with `simctl install`; two worktrees of one app
  install side by side under `.loupe1`/`.loupe2`. `simctl launch
  --terminate-running-process --stdout/--stderr=<log>` with every LOUPE_*
  variable as `SIMCTL_CHILD_*`, including
  `SIMCTL_CHILD_DYLD_INSERT_LIBRARIES=<slot>/LoupeRuntime.dylib`.
- **Runtime, fixtures, patches** compile with `-target
  arm64-apple-ios<ver>-simulator` against the iphonesimulator SDK (no retag, no
  re-sign; module maps from GeneratedModuleMaps-iphonesimulator, device slices
  of xcframeworks skipped). The render server's Unix socket under
  `~/Library/Caches/loupe/sock` works from inside the simulator (simulator
  processes share the Mac's filesystem); dylibs are copied into the app
  container's tmp and `dlopen`ed.
- **Canvases.** All devices render inside the one iPhone device: the render
  window (in the simulator it joins the app's `UIWindowScene` at
  `.alert + 1`, see below) is sized to the canvas, traits are overridden as on
  the Mac (size classes, display scale, content size), iPad canvases also get
  `userInterfaceIdiom = .pad` on the controller (device and window stay phone;
  the header says so), and the safe area converges to the canvas's (extra
  insets may be negative to cut the device's down). No "loupe iPad" device was
  needed: the iPad-idiom override is accepted at the controller.
- `loupe sim status|boot|shutdown|reset` (`reset` erases loupe's device
  only), `loupe doctor` lists the runtime and the device, `loupe clean`
  uninstalls the slot's app from loupe's device.

### Measured (M2, 16 GB, shared with other work; Xcode 27.0, iOS 27.0 runtime)

| Step | Demo | Real app |
|---|---|---|
| runtime compile for the simulator (once per loupe/Xcode) | 28–32 s | – |
| device create + first boot | 54 s | – |
| boot from shutdown | 10.9 s | – |
| first app launch after boot (to the host answering) | 20–33 s | – |
| `up`, cold simulator build | 172 s incl. create/boot (build 28 s) | 6 min arm64+x86_64 (failed), then 72 s arm64 only; `up` 111 s |
| `up` again | 45 s | – |
| render (command / in host) | 0.4–0.8 s / 105–460 ms | 0.4–1.0 s / 190–470 ms |
| `reload --render` | 1.2–2.7 s compile + 0.1 s load | 4.1–6.6 s |
| `act` tap (UIKit touch, SwiftUI activate) | 0.6–0.8 s | – |
| device memory (footprint of launchd_sim and children) | 1.5 GB right after boot, 2.5–3.2 GB with apps run | – |

`--frames` works (SwiftUI motion), but each 3× capture takes ~150 ms in the
simulator, so frames land late (reported as "(at 302 ms)").

### Backend comparison (demo `Settings`, iphone canvas)

| | sim | mac |
|---|---|---|
| UISwitch (bare UIKit) | 63×28 pt | 63×28 pt |
| Form toggle row | 52 pt | 58 pt |
| idiom (device/window/controller) | phone/phone/phone | pad/pad/pad |
| text | crisp at 3× | Mac text rendering, softer |
| list background | iOS systemGroupedBackground | Mac's grayer |

The expected 51×31 pt switch is the pre-iOS 26 control: on the iOS 27
simulator UIKit's switch is 63×28 pt, the same size the Mac reports (its drawing
differs: lighter Liquid Glass green, crisp edges). Row heights, colors and text
rendering differ as the research predicted.

### Problems found and fixed on the way

- A sceneless window in the simulator got the screen's insets (62/34) at some
  screen updates and the status bar's (54/0) at others, so safe areas flipped
  between renders and around `drawHierarchy`; zeroing `UIWindow.safeAreaInsets`
  didn't help. The render window now joins the app's scene there (simless did
  the same for its simulator calibration), which is stable.
- `generic/platform=iOS Simulator` builds arm64 and x86_64; Convex's binary
  xcframework has no x86_64 slice, so the test app failed to link (and the error
  wasn't shown). Simulator builds are `ARCHS=arm64`; link failures now list the
  undefined symbols.
- Garbage collection removed slot folders whose names didn't match a slot id
  (the `-sim` ones) on every command.

### Limitations

- One process per bundle id on the device: a host for another language
  replaces the slot's host (relaunch, ~1–2 s) instead of running beside it.
- Hosts of several apps share the device (and its memory); `mac` is better for
  many agents at once.
- The app's own window shows under the render window on the device's screen;
  nothing is visible since the device is headless.
- UIKit `UIView.animate` motion: not checked in the simulator beyond the end
  state (frames capture SwiftUI motion).

## Measured timings (round 1, mac backend) (M2, 16 GB, shared with other work; Xcode 27.0, macOS 27.0.1)

Demo app (`Examples/LoupeDemo`, ~15 SwiftUI files + 1 UIKit):

| Step | Time |
|---|---|
| first `up` (incl. one-time runtime compile 24 s) | 43.6 s (app build 9.8 s, host start 2.1 s, fixtures dylib 4.9 s) |
| `up` again | 17–20 s |
| `render X` (whole command / in-host render) | 0.3–0.5 s / 90–370 ms |
| `render all --png` (17 fixtures) | ~4 s |
| `reload --render X` (UIKit or SwiftUI edit) | 1.0–1.6 s (compile 0.9–1.4 s + load 0.2 s) |
| `act` (two taps) | 0.2–0.3 s |
| host relaunch (after `down`) | 0.8–2.1 s |

the test app (UIKit `SceneDelegate` app, xcodegen, iOS 26, Swift 5.9, Convex,
Clerk, Nuke, Rive, HealthKit; ~1,000 Swift files):

| Step | Time |
|---|---|
| cold `up` (fresh DerivedData, packages resolved and built, `-jobs 4`) | 314 s (xcodebuild 298 s, host start 3.0 s) |
| warm `up` (no changes) | 35 s (build 17–21 s, host 5.5 s, previews 11 s in the background) |
| fixtures dylib, first compile (cold module cache) / warm | 24 s / 2.6 s |
| `render X` (in-host) | 90–430 ms; ~960 ms for a large recipe screen |
| `render all --png` (5 fixtures) | 10 s first time (host warm-up), ~2 s per command after |
| `reload --render PortionSheet` (UIKit edit) | 4.2 s first, 2.7 s after (compile 2.5 s + load 0.2 s) |
| `render --locale en` (relaunches the host) | 3.4 s |
| `act PortionSheet tap "hinzufügen"` (real touch on a UIKit button) | 0.2 s |
| host memory / idle CPU | 60–85 MB / ~8% (the app's own CA animations and Clerk retries in its hidden window) |

Fixtures rendered: `PortionSheet` (2 states) and `QuantityEditorViewController`
(UIKit, as-is), `ProPaywallScreen` and `PulseCheckInSheet` (SwiftUI), plus 12
fixtures loupe generated from the test app's `#Preview` blocks (UIKit previews
included), on iphone, ipad and landscape.

## Real-app findings (frictions; general ones fixed in loupe)

1. **Fixed: duplicate module maps.** Convex ships a binary xcframework whose
   `module.modulemap` exists in the checkout and, copied by the build, in
   `Products/include`; clang failed the fixtures and previews compile with
   "redefinition of module 'convexmobileFFI'". `Patch.moduleMaps` now keeps one
   map per declared module (the build's copies first).
2. **Fixed: no way to retry fixtures.** When the fixtures failed at `up`, the
   host ran without them and `loupe reload` said "nothing edited". It now
   compiles and loads the fixtures when the host has none.
3. **Fixed: workspace scheme choice** (found with a workspace around the demo):
   `xcodebuild -list` on a workspace lists package schemes first; `init` now
   prefers the scheme named like the workspace or its app project.
4. **Fixed: gray prominent buttons.** The render window is never key, and on
   the Mac UIKit draws controls in inactive windows as inactive.
   Fixtures now get `activeAppearance = .active`.
5. Worked without changes: hook-free startup on a UIKit `SceneDelegate` app
   (host up in ~3 s), xcodegen source folders read from `project.yml`, local
   package detection, HealthKit/Convex/Clerk startup (Convex's Rust networking
   and Clerk's `URLSession` calls fail quietly; loupe reports the blocked
   `URLSession` requests under each render).
6. Not fixed, documented: the host follows the Mac's language (this Mac is
   German, so the test app rendered in German); `--locale en` relaunches it in 3 s.
7. Addressed in round 2 (`settle: finish`, not re-run on the test app): content
   that animates in on appear (the paywall's headline fades in from opacity 0)
   needed `--settle <ms>`. StoreKit products never load (no test session
   possible, see above), so the paywall shows its "plans unavailable" state.
8. Addressed in round 2 (not re-run on the test app): remote images (Nuke) showed
   placeholders because the network was blocked; `--network record` once,
   then replay.
9. Cold builds of a big app are long (5 min here) and dominate the first `up`;
   everything after is seconds. loupe keeps its DerivedData per worktree under
   `~/Library/Caches/loupe/work` (2.6 GB for the test app) and a shared
   compilation cache (capped at 8 GB); `loupe clean` removes a worktree's.

## Known limitations

- Fidelity is simless's: the process is iPad-idiom by default (`--idiom phone`
  opts in, with the Stepper crash probe), text renders 2–4% wider, List rows
  2 pt taller; no scene for fixtures (`UIWindowScene`, `requestGeometryUpdate`,
  scene-based `openURL` don't work in fixtures); keychain supports generic and
  internet passwords only; no entitlements (iCloud, push, real app groups).
- `#Preview` blocks wrapping UIKit report kind `swiftui` in `loupe list` (they
  are wrapped in a representable by the generated code).
- Fixtures and patches need `ENABLE_TESTABILITY=YES` (Debug default) for
  `@testable import`; `up` warns when it's off.
- Patch reload falls back to a full rebuild for edits it can't express
  (extensions of outside types, non-private top-level declarations, stored
  property or signature changes that don't compile in the shadow module, more
  than 40 files). The scoping is simless's regex-based parser.
- The runtime's 15 s start fallback covers apps that never post
  `didFinishLaunching`; an app whose launch blocks the main thread longer than
  `up`'s 60 s start deadline can't be hosted.
- `isolate: true` (sandboxed hosts) was ported to the Unix socket
  (`(deny network-outbound (remote unix-socket (path-regex …)))`) but not
  exercised on this Mac; it also prevents `--network record` (writes go to
  the worktree).
- Hosts idle at a few percent CPU when the app animates in its own hidden
  window; they exit after 30 idle minutes (`hostIdleMinutes`; extra language
  hosts after 10).
- `--frames` on the Mac picks one window per fixture by its kind (see round 4).
- Removed from v0.1 (present in simless): `test`, `test ui`, `calibrate`,
  test-host prewarm, package test builds, the XCUITest shim.
