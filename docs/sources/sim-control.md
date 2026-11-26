# Simulator control and agent tooling: source study

Sources studied (read-only, nothing built or run):

| Submodule | Upstream | License | Commit studied |
|---|---|---|---|
| `vendor/baguette` | tddworks/baguette | Apache-2.0 | `3a2e242` (2026-11-26) |
| `vendor/serve-sim` | EvanBacon/serve-sim | Apache-2.0 | `0d211d6` (2026-11-25) |
| `vendor/agent-device` | callstack/agent-device | MIT (snapshot bridge also carries `LICENSE.idb`) | `2d29b6d` (2026-11-26) |
| `vendor/MobileBuildMCP` | getsentry/MobileBuildMCP (formerly XcodeBuildMCP) | MIT | `2998ac7` (2026-10-22) |

Paths below are relative to each submodule root unless they start with `vendor/`.
"(unverified)" marks claims I took from upstream docs or comments and could not confirm from code alone.
The host Mac has **Xcode 27.0** selected (`/Applications/Xcode.app`). That matters because Xcode 27's Device Hub breaks the legacy host input path (see Limitations).

---

## Summary

- **Three ways to inject input** appear across these projects:
  1. **Host-side Indigo HID** through SimulatorKit's private `SimDeviceLegacyHIDClient` (baguette, serve-sim). This is the fastest path: a few ms per event, no process inside the simulator, no XCTest. It is reverse engineered. The two projects even disagree on the C signature of `IndigoHIDMessageForMouseNSEvent`, and on Xcode 27 Device Hub can "shadow" it.
  2. **XCTest inside the simulator** (agent-device's XCUITest runner). Public `XCUIElement`/`XCUICoordinate` plus private `XCSynthesizedEventRecord`, and guest-side `IOHIDEventSystemClientDispatchEvent` for edge touches. It is the most robust, and Device Hub doesn't affect it, but you must build the runner with `xcodebuild build-for-testing` and keep an `xcodebuild test-without-building` process alive.
  3. **Shelling out to AXe** (MobileBuildMCP), which wraps idb's FBSimulatorControl. Every action spawns a process.
- **Screen capture.** baguette and serve-sim both register callbacks on `SimDevice.io` framebuffer descriptors (`com.apple.framebuffer.display`) and read the `IOSurface` directly, then encode with VideoToolbox H.264 or JPEG. agent-device and MobileBuildMCP shell out to `xcrun simctl io <udid> screenshot` / `recordVideo` (MobileBuildMCP records video through AXe).
- **Accessibility tree.** baguette and serve-sim drive the private `AccessibilityPlatformTranslation` framework (`AXPTranslator`) from the host, bridged onto `-[SimDevice sendAccessibilityRequestAsync:…]` (the pattern comes from idb and AXe). agent-device uses a guest-side Objective-C reader built on `XCTAccessibilityFramework` for iOS Simulator snapshots, with XCTest as the fallback and the authority. MobileBuildMCP uses `axe describe-ui`.
- **Element refs.** serve-sim (`@eN`, per-device server-side ref state with strict identity-carry rules), agent-device (`@eN`/`@eN-sN`, daemon-owned "ref frame" that every mutation expires), and MobileBuildMCP (`elementRef` plus `screenHash`, with snapshot expiry) all have refs. baguette has no refs. It addresses elements by label or identifier (`tap --label`, `fill --label`) and presses them through `accessibilityPerformPress`.
- **Builds.** Only MobileBuildMCP drives `xcodebuild`. It assembles argv itself (`-skipMacroValidation`, scoped `-derivedDataPath`, `-collect-test-diagnostics never`, …), parses raw output with its own regex line parsers (no xcbeautify), reads test results with `xcresulttool`, and launches with `simctl launch --console-pty` plus `simctl spawn … log stream`.
- **Recommendation for loupe.** Own a small Swift core. For host-side HID, framebuffer and AXPTranslator, depend on **BaguetteKit** (baguette's library product), pinned by revision, or fork its five or six core files under Apache-2.0. Port serve-sim's settle detector and a simplified version of its ref rules. Reimplement a thin `xcodebuild` driver using MobileBuildMCP's argv and parser recipe instead of depending on it. Keep agent-device as an optional fallback for cases where the private host path fails. Use serve-sim only when a human wants to watch. Details are in the last section.

---

## baguette (tddworks, Apache-2.0)

### Architecture

- A Swift 6.4 package for macOS 15+ (`Package.swift`) with three products: the `baguette` CLI, the **`BaguetteKit`** library (the device model plus every device family, with no CLI and no HTTP server), and `BaguetteCoreDevice` (physical iPhones over CoreDevice, weak-linked).
- Layering (`docs/ARCHITECTURE.md`, `AGENTS.md`): `Sources/Commands` (CLI) and `Sources/Server` (`baguette serve`, Hummingbird HTTP and WebSocket) sit above `Sources/Devices/<family>` (Simulator, iPhone, Android, Mac, CompanionPhone), which sit above `Sources/Device` (values plus `@Mockable` role protocols: `Touch`, `Press`, `Key`, `Screen`, `Stream`, `Accessibility`, …). Every private-API call is isolated in `Internal/System/*.swift`, at most 100 lines per file.
- **SimulatorKit and CoreSimulator are not linked.** They are `dlopen`ed at runtime after `xcode-select -p`, so baguette works with any Xcode install location (`Package.swift` comment; `Sources/Devices/Simulator/Internal/System/IndigoFunctions.swift`).
- Two ways in share one pipeline. `baguette input` reads JSON lines on stdin. `baguette serve` takes WebSocket text frames. Both go `GestureDispatcher` → role → `IndigoHIDInput`. Each process spawn costs about 1.2 s of framework resolution, and HID has about 40 ms of one-time warm-up, so long-lived `baguette input` sessions are recommended (`docs/ARCHITECTURE.md`).

### Input injection (host HID through SimulatorKit)

- `Sources/Devices/Simulator/Internal/System/SimulatorKitIndigoChannel.swift` allocates `_TtC12SimulatorKit24SimDeviceLegacyHIDClient` via `initWithDevice:error:`. Messages are sent with `sendWithMessage:freeWhenDone:completionQueue:completion:` and the caller waits up to 5 s for the Mach send completion (`Internal/Input/IndigoHIDMessage.swift`). Success means **transport completed, not that the guest consumed the event**.
- Message builders are resolved with `dlsym` (`IndigoFunctions.swift`): `IndigoHIDMessageForMouseNSEvent` (used in a **9-arg** shape; the comment says the real ABI is 7 args but the 9-arg shape is the one verified, and "a wrong shape crashes backboardd"), `…ForButton`, `…ForHIDArbitrary` (page/usage keys and buttons), `…ForScrollEvent`, `…ToCreatePointerService`/`MouseService`/`CarPlayService`.
- **One-finger touches** (tap, swipe, touch1 streaming, edge gestures) don't use the mouse builder. `Internal/Input/IOHIDDigitizerDispatch.swift` builds a real `IOHIDEventCreateDigitizerEvent` parent with a finger child and runs it through `IndigoHIDMessageForTrackpadEventFromHIDEventRef`. It then **patches byte offsets** 0x6c/0x10c to target `0x32` and 0x3a–0x3b/0xda–0xdb to the edge bitmask (bottom = `0x01`, for home-indicator gestures). Two-finger gestures use the 9-arg mouse builder with target `0x32`.
- The mouse message must be **built on the main thread**, because it reads AppKit NSEvent thread-local state. Otherwise the simulator silently drops it (`MainThread.swift`, `ARCHITECTURE.md`).
- Coordinates on the wire are **device points** plus the screen `width`/`height`. `IndigoHIDInput` normalizes them to 0–1 (`Internal/Input/IndigoHIDInput.swift`).
- Keyboard: HID page 7, US-ASCII only. Other text goes through `paste` (pasteboard, then Cmd+V). The default key hold was measured down from 100 ms to 20–30 ms with exact text (`docs/features/accessibility/agent-performance.md`).
- `siri` crashes backboardd and is rejected. `touch1-*` pinches read as a pan (`AGENTS.md`, Known limits).

### Screen capture and streaming

- `Internal/Screen/SimulatorKitScreen.swift`: `device.io` → `deviceIOPorts`, filtered to `portIdentifier == "com.apple.framebuffer.display"` → `descriptor`. It registers `registerScreenCallbacksWithUUID:callbackQueue:frameCallback:surfacesChangedCallback:propertiesChangedCallback:` and, on each callback, reads `framebufferSurface` (an `IOSurface`, one XPC round trip). Captures are coalesced so only one is pending at a time (`PendingCapture`), each capture drains its own autorelease pool, an idle-floor timer re-pulls frames, and the largest plane is picked unless a display binding says otherwise.
- Encoders live in `Sources/Device/Abilities/Capture/Internal/`: MJPEG (`JPEGEncoder`), AVCC H.264 (`VideoEncoder`, VideoToolbox), `AVAssetWriterReel` for `record`, WebRTC/WHEP (`Sources/WebRTCKit`, with BoringSSL from swift-nio-ssl for DTLS-SRTP). Stream knobs (fps, bitrate, scale) can be retuned live (`ReconfigParser`).
- `baguette screenshot` takes one framebuffer frame. It supports App Store sizes and `--metadata-output` pixel geometry (`docs/commands.md`).

### Accessibility tree

- `Internal/Accessibility/AXPTranslatorAccessibility.swift`: `AXPTranslator` with a `bridgeTokenDelegate` that routes each `AXPTranslatorRequest` to that device's `-sendAccessibilityRequestAsync:` XPC. A fresh UUID token is registered per call and set on every sub-translation, and the walk goes through `AXPMacPlatformElement.accessibilityChildren` (max depth 60, 5 s per XPC call). The code says the recipe was "cribbed from cameroncooke/AXe + SilbercueSwift's AXPBridge.swift".
- The frontmost PID can't be trusted from the bridge on iOS 26.5 and later (it can answer empty). baguette falls back to a **guest helper**: `xcrun simctl spawn <udid> <HingeControl> frontmost` (`GuestFrontmost.swift`). A library host must supply that helper binary itself (`CoreSimulators(hingeControl:)`, see `ARCHITECTURE.md`).
- Frames are rotated into native panel points, the same space HID input uses, so values can be fed straight back into gestures. A geometry change between the before and after reads fails the query.
- Agent-shaped output: `describe-ui --short` and `--then-describe-ui` on `tap`, `fill` and `launch` return "affordances" (what can be tapped or filled, by name) plus on-screen text, about 67 tokens. The full tree is about 1,300 tokens (`agent-performance.md`).
- **Addressing is by name, not by ref.** `tap --label` finds the element (polling up to 5 s) and **presses it through `accessibilityPerformPress`** with no finger involved. It falls back to a real touch only when the press can't find the element, and `--touch` forces a finger (`Sources/Device/Abilities/UI/LabelTap.swift`). It never retries, because a second tap on "Pay" could pay twice. `fill` focuses, clears with Cmd+A then Backspace, types or pastes, **reads the value back**, and retries once (`docs/features/fill/README.md`).

### CLI / MCP surface

- CLI (`docs/commands.md`): `list`, `boot` (heals Device Hub), `shutdown`, `launch [--relaunch] [--then-describe-ui]`, `input` (JSONL session), `stream`, `tap`, `double-tap`, `swipe`, `pinch`, `pan`, `press`, `key`, `type`, `fill`, `paste`, `clipboard`, `screenshot`, `record`, `describe-ui [--x --y] [--short]`, `logs` (wraps `log stream` with `--bundle-id`/`--predicate`), `serve`, `orientation`, `interface` (appearance, contrast, text size), `status-bar`, `location`, `motion`, `network`, `install`, `add-media`, `openurl`, `heal`, `defaults`, plugins.
- HTTP: `baguette serve` on `127.0.0.1:8421` (routes in `docs/serve.md`). Its HTTP input verifies nothing: "ok" means sent.
- **No MCP server.** `baguette mcp` is designed but explicitly not built (`docs/features/accessibility/mcp.md`). Ships a skill (`skills/baguette`).

### Speed

Measured upstream on an M4 Pro, iPhone 17 Pro, iOS 27 (`agent-performance.md`, `mcp.md`): `describe-ui` about 0.68 s per process. Over HTTP, a full tree read takes about 790 ms, a tap at a point 186–202 ms, and typing 16 characters 691 ms. A sign-in with one command per step takes 5.1 s; in a single `baguette input` session it takes 4.1 s.

---

## serve-sim (EvanBacon, Apache-2.0)

### Architecture

- An npm CLI (`packages/serve-sim`, Node 20+) plus a React preview UI. The native side is now an **in-process N-API addon** written in Swift with node-swift (`packages/serve-sim/Package.swift`, `Sources/SimNative/*`). It replaced the spawned `serve-sim-bin` helper. The README's "How it works" diagram, which still shows "simctl io → serve-sim-bin", is stale.
- Each device gets a stream server (default port 3100) with `/stream.mjpeg`, binary `/ws` input, `/config`, `/ax`, `/ax/snapshot`, `/ax/act`, `/ax/settle` and `/foreground`. A preview middleware runs on port 3200 (`skills/serve-sim/references/endpoints.md`). It can be embedded in Metro, Vite or Express (`serve-sim/middleware`). State lives in `$TMPDIR/serve-sim/`.
- **Persistent control process** (`src/control-daemon.ts`): a Unix-socket daemon with pre-warmed Node workers. A warm `tap` takes 84.8 ms p50 against 113.3 ms cold. It never starts inside a known agent sandbox (`SANDBOX_RUNTIME`, `CODEX_SANDBOX`) and exits after 5 idle minutes.
- Guest helpers: camera injection dylib (`Sources/SimCameraInjector`), Duo HID helper, AX settings helper.

### Input injection

- `Sources/SimNative/HIDInjector.swift`: also `SimDeviceLegacyHIDClient` plus Indigo builders found via `dlsym(RTLD_DEFAULT, …)`. But it calls `IndigoHIDMessageForMouseNSEvent` with the **7-arg** shape `(CGPoint*, CGPoint*, target, eventType, width=1.0, height=1.0, edge)`, with edge codes none 0, left 1, top 2, bottom 3, right 4, target `0x32` (`0x40000001` for iPhone Duo). baguette instead uses a 9-arg shape and, for one finger, the IOHIDEvent-and-byte-patch recipe. That two working tools disagree shows the ABI is reverse engineered and unsettled.
- Buttons use `IndigoHIDMessageForHIDArbitrary` with page/usage codes from DeviceKit `chrome.json`. Keys use `IndigoHIDMessageForKeyboardArbitrary`; the crown uses `…ForDigitalCrownEvent`. Orientation goes over the PurpleWorkspacePort/GSEvent Mach path, as idb does. Scroll is done as a touch drag, because synthetic scroll events are ignored.
- `HIDClientChannel`/`HIDDeliveryGate` (`Sources/SimNativeSupport`) drop input unless the device is Booted, and rebuild the client after a reboot.
- **Xcode 27 keyboard**: `DeviceHubKeyboardBridge.swift` posts macOS `CGEvent`s to the Device Hub app (`com.apple.dt.Devices`). It first checks through macOS Accessibility that the right simulator window is visible and focused. The comment says that "the iOS 27 guest no longer consumes" legacy Indigo keyboard messages. This needs a visible Device Hub window and the Accessibility (TCC) permission, so it doesn't work headless.
- `serve-sim repair-input` (explicit, never automatic) restarts SpringBoard when Device Hub has shadowed legacy input. A shadowed device answers `503 input_shadowed`.

### Screen capture and streaming

- `Sources/SimNative/FrameCapture.swift`: the same `SimDevice.io` → framebuffer descriptor → `registerScreenCallbacks…` → `framebufferSurface` mechanism as baguette. It wraps the IOSurface as a `CVPixelBuffer` without copying and deep-copies only when a consumer needs the pixels, then encodes with VideoToolbox H.264 (`H264Encoder.swift`) or JPEG. A 5 fps idle floor exists for MJPEG `<img>` clients. `ContentChangeCounter` counts **IOSurface seed changes**, which reveal whether pixels actually changed (idle re-emits don't count).
- Recording: `ScreenRecorder.swift` writes a native-resolution 60 fps H.264/HEVC MP4 plus an `.index.jsonl` sidecar of frames and input. `record frame|diff|changes` analyze it offline. There is also an opt-in rolling buffer of recent small JPEG frames (`src/rolling-buffer.ts`).

### Accessibility tree and refs

- `Sources/SimNative/AccessibilityBridge.swift` is ported from idb's `FBSimulatorAccessibilityCommands.m` (MIT): `AXPTranslator.frontmostApplicationWithDisplayId:bridgeDelegateToken:` → `macPlatformElementFromTranslation:`, then a recursive walk. After that comes **grid hit-test discovery**: `objectAtPoint:displayId:bridgeDelegateToken:` on a 32 pt grid with a 600-probe budget, to find children that scroll and collection views hide from the walk. Output is capped at 500 elements and depth 80, and uses an axe-compatible JSON shape.
- `src/ax-refs.ts` is pure TypeScript. It numbers "interesting", visible elements `@e1…@eN` in tree order. Later snapshots **carry a ref over only when identity is unambiguous** (unique id or label plus surviving surrounding context, or a matching frame for duplicates). Otherwise the ref retires, so a stale ref fails loudly instead of tapping whatever now sits in its slot.
- `src/ax-agent.ts`: `tap @eN` re-reads the live tree, then **taps the element's current center through HID** (a real touch, not an AX press). Unknown, stale or offscreen refs refuse with `404`/`409`, and nothing is tapped.
- `src/ax-settle.ts` is the best settle design of the four. Its primary signal is "frames quiet": the IOSurface content counter stays unchanged for a short window, then **one** AX read confirms, ignoring the 1–2 frame redraw the AX read causes itself. When frames are busy (a caret or spinner), it falls back to two matching AX reads. The default hard timeout is 3 s. The comment measures an iOS 27 push at about 0.9 s of transition plus 250 ms plus one AX read of about 700 ms.

### CLI / MCP surface

- CLI (`packages/serve-sim/README.md`): `serve-sim [device]` (preview), `--detach`, `--list`, `--kill`, `tap <x> <y>` (normalized 0–1) or `tap @eN [--settle]`, `gesture '<json>'`, `button`, `type`, `paste` (via `devicectl` pasteboard with readback), `rotate`, `ui <option>`, `fold`, `repair-input`, `memory-warning`, `event-log`, `exec` (only with `--allow-exec`), `doctor`, `record …`, `buffer …`, `ax [--refs] [--all] [--text]`, `settle`, `control …`, `camera …`.
- **No MCP server.** It ships a skill (`skills/serve-sim`), a Claude Code Desktop `launch.json` recipe, and Expo middleware.

---

## agent-device (callstack, MIT)

### Architecture

- A TypeScript monorepo (`packages/*`, Node 22.12+) with a **daemon that owns sessions**. A command registry routes to "platform runtimes" for Apple, Android, HarmonyOS, Vega, Linux, web and cloud providers (`CONTEXT.md`, `docs/adr/0003`, `0019`, `0022`). Surfaces are the CLI, `agent-device mcp` (stdio MCP over the same execution path), and a typed Node client (`createAgentDeviceClient`).
- **Device claims**: host-global exclusive ownership of a simulator per session, scoped to the caller's git worktree, so parallel agents don't take each other's devices (`README.md`, ADR 0021/0030). `device status` and `device release --stale` manage claims.
- Replay: `.ad` scripts, Maestro YAML export, an event journal (ADR 0012/0018).

### Input injection (XCTest runner inside the simulator)

- `apple/runner/AgentDeviceRunner`: an XCUITest bundle that serves `POST /command` (HTTP/JSON on `127.0.0.1:<port>`). Each launch gets a 24-byte token passed through the xctestrun environment (`apple/runner/RUNNER_PROTOCOL.md`).
- The host builds it once per toolchain and caches it: `xcodebuild build-for-testing` (`packages/apple-runner/src/runner-artifact.ts`). It is then started with `xcodebuild test-without-building` (`runner-process-launch.ts`), which stays alive for the session. Runner leases and recycling are in `packages/apple-runner/src/runner-lease.ts` and `runner-recycle-ledger.ts`.
- Taps and typing use XCTest. Precise gestures use **private XCTest event synthesis**: `XCSynthesizedEventRecord` plus `XCPointerEventPath`, `setTargetProcessID:`, `synthesizeWithError:` (`RunnerXCTestEventBridge.m`, `RunnerSynthesizedGesture.m`). Simulator **edge touches** use guest-side IOKit (`IOHIDEventCreateDigitizerEvent` … `IOHIDEventSystemClientDispatchEvent`) from inside the runner (`RunnerSimulatorEdgeTouch.m`).
- **No host-side Indigo HID anywhere in the repo** (a grep for `Indigo` and `SimDeviceLegacyHIDClient` finds nothing). So Device Hub's shadowing of legacy input shouldn't affect it (inferred, unverified).

### Screen capture

- Screenshots: `xcrun simctl io <udid> screenshot [--mask=black] [--display …]` with a retry policy (`packages/platform-apple/src/core/screenshot.ts`). Recording: `simctl io recordVideo` (`packages/platform-apple/src/simctl-facade.ts`). Physical devices use `devicectl device capture screenshot`. The runner can also record (`RunnerTests+ScreenRecorder.swift`).

### Accessibility tree and refs

- Two public modes (ADR 0004): **interactive** (`snapshot -i`, agent-facing refs) and **raw** (full XCTest hierarchy for diagnostics).
- iPhone and iPad Simulator snapshots go through the **host AX bridge** (`apple/snapshot-bridge/`). This is an Objective-C guest process, **compiled with clang for the iOS Simulator on first use** (never shipped prebuilt). It uses `XCTAccessibilityFramework`'s remote-access client and `userTestingSnapshotForElement:options:error:`, pinned to the idb v1.5.2 shape, and talks to the host with length-prefixed JSON frames. It refuses, and the capture is routed to XCTest, when: system UI covers the app, the iPad window isn't full screen, the orientation can't be resolved, the tree changed between reads, or `AXRemoteElement` content is on screen (WKWebView, share extensions).
- XCTest stays the authority and the fallback. A slow or failed XCTest snapshot "penalizes" the channel for that bundle (a 3 s threshold), and a private-AX tier inside the runner continues past the AX server's per-request depth limit (`kAXErrorIllegalArgument`) (`apple/runner/README.md`).
- **Refs** (ADR 0014): a session owns one immutable **ref frame** (epoch `refsGeneration`). A full snapshot issues it; a `--settle` diff issues a partial one. **Every mutating command expires the frame right before the device operation**, so refs are valid only in the latest output. Rejections are typed (`ref_frame_expired`, `ref_generation_mismatch`, `ref_not_issued`, …). Refs look like `@e12` or `@e12-s4`.

### CLI / MCP surface

- Agent loop (`skills/agent-device/SKILL.md`): `open <app> --platform ios` (returns the first snapshot), then `press|click|fill|longpress <@ref|selector> --settle` (each prints a diff), `scroll <dir> [--until <selector>]`, `back`, `wait text|stable|absent`, `is`, `get`, `find`, `screenshot <path>`, `close [--shutdown]`. Also `install`/`reinstall`/`uninstall`, logs, traces, `audit` (accessibility), `metro reload`, `capabilities --platform`, `doctor`, `help <topic>`.
- MCP: `agent-device mcp` exposes the installed commands as tools.

### Speed

There are no first-party latency numbers in the checkout (unverified). The cost structure is clear, though: a one-time `build-for-testing` of the runner (a heavy `xcodebuild`, which matters on a 16 GB host), a long-lived `xcodebuild test-without-building` plus runner per session, and a Node daemon.

---

## MobileBuildMCP (getsentry, formerly XcodeBuildMCP, MIT)

### Architecture

- A TypeScript MCP server and CLI (`mobilebuildmcp mcp`, `mobilebuildmcp simulator build …`), Node 18+. Tools are declared in `manifests/tools/*.yaml` and grouped into **workflows** (`manifests/workflows/*.yaml`; `simulator` is on by default). The CLI uses a per-workspace daemon for stateful work like log capture and debugging (`src/daemon/`).
- About 80 tools in `src/mcp/tools/`: `simulator` (build_sim, build_run_sim, test_sim, install, launch, stop, list, boot, record_sim_video, screenshot, snapshot_ui), `simulator-management` (appearance, location, status bar, keyboard toggles, erase), `ui-automation` (tap, swipe, gesture, type_text, key_press, button, long_press, drag, touch, wait_for_ui, batch), `device`, `macos`, `swift-package`, `debugging` (LLDB attach, breakpoints), `coverage`, `project-discovery`, `project-scaffolding`, `xcode-ide` (a bridge to Xcode's own `xcrun mcpbridge`).
- **Sentry telemetry is on by default.** Opt out with `MOBILEBUILDMCP_SENTRY_DISABLED=true` or `SENTRY_DISABLED=true` (`src/utils/sentry.ts`).

### Build driving and log parsing (the part worth copying)

- `src/utils/build-utils.ts` assembles argv directly: `xcodebuild -workspace|-project … -scheme … [-configuration] -skipMacroValidation -destination <platform=iOS Simulator,id=UDID | name+OS:latest> -collect-test-diagnostics never [COMPILER_INDEX_STORE_ENABLE=NO ONLY_ACTIVE_ARCH=YES -packageCachePath … for simulator test actions] -derivedDataPath <scoped> [extraArgs] <action>`. **It passes no `-jobs` flag**, so a 16 GB host has to add `-jobs 4` itself.
- DerivedData is scoped per workspace and project: `<workspace-layout>/derivedData/<name>-<hash>` (`src/utils/derived-data-path.ts`). This isolates worktrees.
- Optional `xcodemake` incremental builds: the script is downloaded at a pinned commit and checked against a SHA-256 (`src/utils/xcodemake.ts`).
- Streaming parse: `xcodebuild-pipeline.ts` feeds stdout and stderr to `xcodebuild-event-parser.ts`, which uses the regexes in `xcodebuild-line-parsers.ts` and `swift-testing-line-parsers.ts`. Stages: `RESOLVING_PACKAGES` (e.g. `Resolve Package Graph`), `COMPILING` (`SwiftCompile`, `CompileC`, `PhaseScriptExecution`, `CodeSign`, …), `LINKING` (`Ld`), `RUN_TESTS`. It emits typed fragments: `build-stage`, `compiler-diagnostic` (`error:`/`fatal error:` with location), `test-progress`, `test-case-result`, `test-failure`. **There is no xcbeautify or xcpretty dependency.** The full log is kept on disk (`xcodebuild-log-capture.ts`).
- Test results: `xcrun xcresulttool get test-results summary --path … --compact` and `… tests` (`src/utils/xcresult-test-failures.ts`). It also supports `build-for-testing` to a portable `.xctestproducts` followed by `test` from the products.
- Run with logs (`src/utils/simulator-steps.ts`): `simctl launch --console-pty --terminate-running-process` captures print/NSLog to a file, then an idempotent second `simctl launch` reads the PID. OSLog comes from `simctl spawn <udid> log stream …`, with a session registry in `src/utils/log-capture/`.

### UI automation

- Every UI action shells out to a **bundled AXe binary** (cameroncooke/AXe, pinned `1.8.0` in `.axe-version`, downloaded from GitHub releases with its FBSimulatorControl frameworks by `scripts/bundle-axe.sh`; resolved in `src/utils/axe-helpers.ts`). AXe wraps idb's frameworks, so each action pays process start plus framework load (no figure measured here). Baguette's README says idb/AXe's 5-arg HID call broke on iOS 26. Whether AXe 1.8.0 has since changed that isn't visible from this checkout (unverified).
- `snapshot_ui` runs `axe describe-ui` and produces a `RuntimeSnapshotV1` (`src/types/ui-snapshot.ts`): elements with `ref`, role, label, value, identifier, frame, state and allowed actions, plus a `screenHash`, `seq` and `expiresAtMs`. `sinceScreenHash` returns "unchanged" when nothing changed. Actions take an `elementRef`. `semantic-tap.ts` prefers an AXe selector (id, label or value, when unique by type) and otherwise taps the activation point.
- Screenshots: `simctl io <udid> screenshot`, then a `sips` JPEG optimization and rotation (`src/mcp/tools/ui-automation/screenshot.ts`). Video: `axe record-video` (`src/utils/video_capture.ts`).

---

## Comparison

| | baguette | serve-sim | agent-device | MobileBuildMCP |
|---|---|---|---|---|
| **Input** | Host Indigo HID via `SimDeviceLegacyHIDClient`; 9-arg mouse builder for two fingers; IOHIDEvent plus byte-patched Indigo message for one finger; Device Hub "heal" | Host Indigo HID, 7-arg mouse builder; CGEvent bridge into Device Hub for Xcode 27 keyboard; explicit `repair-input` | XCTest runner in the sim (XCUI APIs plus private `XCSynthesizedEventRecord`, guest IOHID for edges) | AXe CLI per action (idb FBSimulatorControl) |
| **Capture** | SimulatorKit framebuffer IOSurface callbacks → JPEG, H.264 (VideoToolbox), WebRTC; `record` via AVAssetWriter | Same IOSurface callbacks → CVPixelBuffer → H.264 over WS or MJPEG; indexed MP4 recording; rolling buffer | `simctl io screenshot` / `recordVideo` | `simctl io screenshot` plus sips; `axe record-video` |
| **A11y tree** | Host `AXPTranslator` bridged to `SimDevice` AX XPC, plus a guest helper for the frontmost PID | Host `AXPTranslator` walk plus 32 pt grid hit-test discovery (≤500 nodes) | Guest ObjC reader on `XCTAccessibilityFramework` (sim), with XCTest snapshot fallback and authority | `axe describe-ui` |
| **Refs** | None; names and labels; AX press (`accessibilityPerformPress`) with touch fallback | `@eN`, server-side, strict identity carry-over, HID tap at the live center | `@eN[-sN]`, daemon ref frame expired by every mutation | `elementRef` plus `screenHash`, with expiry |
| **Settle / verify** | `--then-describe-ui`; `fill` reads the value back | Frames-quiet (IOSurface seed) plus one AX read; diff | `--settle` diff; `wait stable/text/absent` | `wait_for_ui`, post-action snapshot |
| **Build** | None (`install` only) | None | Builds only its own runner | Full `xcodebuild` build, test, run; xcresult; LLDB; coverage |
| **Speed** | ms per HID event warm; ~1.2 s per CLI spawn; ~0.7 s per full AX read | ~85 ms warm `tap` via the control daemon; ~0.7 s per AX read on iOS 27 | Not measured here; runner build and launch dominate the first use | Spawn per AXe call; build speed is xcodebuild's |
| **Runtime deps** | One Swift binary or SwiftPM library; Xcode 26+ (private frameworks via dlopen); guest helper binary for AX frontmost | Node 20+, N-API addon, arm64 only | Node 22.12+, daemon, xcodebuild-built XCUITest runner, clang (guest AX bridge) | Node 18+ or Homebrew, bundled AXe plus frameworks, Sentry telemetry |
| **Surfaces** | CLI, JSONL `input` session, HTTP/WS `serve`, Swift library; no MCP | CLI, HTTP/WS, middleware, skill; no MCP | CLI, MCP, Node SDK, skills | MCP, CLI, skills |
| **License** | Apache-2.0 | Apache-2.0 | MIT (plus idb attribution) | MIT (bundles MIT AXe) |

---

## Limitations and fragility

1. **Everything host-side is private API.** That includes the SimulatorKit Indigo builders, `SimDeviceLegacyHIDClient`, `SimDevice.io` framebuffer descriptors, `AccessibilityPlatformTranslation`/`AXPTranslator`, and on the XCTest side `XCSynthesizedEventRecord`. Each Xcode major has broken at least one of them: iOS 26 broke the 5-arg HID call, and iOS 26.5 broke the frontmost read through the AX bridge.
2. **The HID ABI is unsettled.** baguette (9-arg; edge as patched bitmask, bottom = 0x01) and serve-sim (7-arg; edge argument, bottom = 3) both claim to work on iOS 26, yet build messages differently. A wrong shape can **crash backboardd** (baguette's comment), which kills every app in the simulator.
3. **Xcode 27 Device Hub (installed on this Mac).** It attaches its own HID daemon and tears down the legacy services. Host HID then reports `ok` and does nothing (baguette #77). Repairing it restarts SpringBoard and kills running apps (`baguette heal`, `serve-sim repair-input`). serve-sim says the iOS 27 guest ignores legacy Indigo keyboard input once Device Hub owns input, and its workaround needs a visible, focused Device Hub window plus the macOS Accessibility permission, which doesn't fit a headless server. You can check with `xcrun simctl spawn <udid> notifyutil -g com.apple.coredevice.dtuhidd.active` (from `docs/features/device-hub/README.md`). The XCTest path (agent-device) doesn't go through legacy HID (inferred).
4. **"ok" means sent, not landed.** Indigo completion is a Mach send result. Only read-back (baguette `fill`) or a settle diff (serve-sim, agent-device) verifies the effect.
5. **AX coverage gaps.** A single-process reader can't see `AXRemoteElement` content (WKWebView, share and other extensions); agent-device refuses and falls back to XCTest. Scroll and collection containers can hide children from the recursive walk (serve-sim adds grid probing). Freshly launched apps can show an empty tree until a guest AX client connects (baguette). Full reads cost about 0.5–0.8 s, so settle logic should avoid redundant reads.
6. **AX press is not a user tap.** baguette's default `tap --label` uses `accessibilityPerformPress`, which works on elements a finger can't reach (occluded or off-screen). A final-verification pass should tap with a real touch at the element's current center, as serve-sim does or as `baguette tap --touch` does.
7. **Keyboard limits.** HID typing is US-ASCII on HID page 7. Unicode needs pasteboard plus Cmd+V, which overwrites the simulator pasteboard.
8. **Main-thread constraint.** The mouse Indigo builder must run on the main thread of the host process. That constrains any embedding of BaguetteKit (for example, no hidden background-only daemon without a run loop; unverified for CLI usage, since baguette itself runs as a CLI).
9. **Cost on a 16 GB host.** agent-device's `build-for-testing` of the runner is a real Xcode build the first time and after each toolchain change. Live H.264 streaming (baguette, serve-sim) keeps a VideoToolbox session busy. Run one simulator at a time and stop streams when done.
10. **Doc drift.** serve-sim's README still describes a `simctl io` helper process, while the code uses an in-process N-API addon. baguette's AX MCP doc describes an unbuilt command. Trust code over READMEs.

---

## What loupe should take / change

### Simulator pass for final verification

Goal: after an agent changes code, loupe boots or reuses one simulator, installs and launches the build, and drives the change. It returns compact evidence (screenshot, the relevant AX snapshot, a settle diff, log errors or crash) with a pass or fail verdict, all on a 16 GB machine shared with other agents.

**Depend on BaguetteKit, pinned by revision, as the core host path.** Fall back to forking it under Apache-2.0 with a NOTICE if upstream churn hurts.

- Why: it is the only one of the four that is a reusable **Swift library** (`BaguetteKit`) with the up-to-date iOS 26/27 HID recipe, the Device Hub heal, the IOSurface framebuffer screen, and the AXPTranslator reader with the iOS 26.5 frontmost workaround. It needs no Node, no XCTest build and no daemon, and input takes milliseconds. It is also unit-tested behind `@Mockable` seams, which suits wrapping.
- If loupe forks instead, the minimal file set (all under `Sources/Devices/Simulator/Internal/`) is: `Input/IndigoHIDInput.swift`, `Input/IOHIDDigitizerDispatch.swift`, `Input/IndigoHIDMessage.swift`, `System/IndigoFunctions.swift`, `System/SimulatorKitIndigoChannel.swift`, `Screen/SimulatorKitScreen.swift`, `Accessibility/AXPTranslatorAccessibility.swift` + `GuestFrontmost.swift`, plus `CoreSimulators`' device resolution and the `HingeControl` guest helper (`Injected/HingeControl`), which a library host must provide.
- Caveat: BaguetteKit's package graph still resolves Hummingbird, swift-nio-ssl and ArgumentParser, even though the library target doesn't link the server.

**Build loupe's own agent layer on top, porting ideas instead of depending on Node packages:**

- **Refs**: port a simplified version of serve-sim's `src/ax-refs.ts` rules. Number visible interactive elements `@eN`, and keep a ref only when its identity is unambiguous (id or unique label plus a matching frame). Otherwise retire it and fail loudly. Adopt agent-device's ADR 0014 rule that **every mutation expires the ref set**, so refs are valid only in the latest output.
- **Settle**: port serve-sim's `src/ax-settle.ts` algorithm (IOSurface seed counter quiet for about 250 ms, then one AX read, tolerating the read's own redraw, with an AX-signature fallback and a hard 3 s default timeout). Baguette's `Screen` already hands over IOSurfaces, so loupe can read `IOSurfaceGetSeed` on them.
- **Tap semantics**: default to a real HID touch at the element's live center (serve-sim style). Offer AX press only as an explicit opt-in.
- **Text**: use baguette's `fill` contract (focus, clear, type or paste, read back, `ok` only when the field shows the text).
- **Device Hub**: detect with `notifyutil -g com.apple.coredevice.dtuhidd.active` before input. If shadowed, report it as a typed error. Run the heal only automatically on a simulator that loupe itself booted, because healing kills apps; otherwise ask.
- **Screenshots**: framebuffer IOSurface → PNG via BaguetteKit. Keep `xcrun simctl io <udid> screenshot` as a no-private-API fallback.
- **Logs and crashes**: `simctl spawn <udid> log stream --style ndjson --predicate 'subsystem == "<bundle>" OR process == "<exe>"'`, plus `simctl launch --console-pty` for stdout. Detect crashes via `~/Library/Logs/DiagnosticReports/*.ips` newer than launch (to verify on implementation).

**Don't depend on agent-device. Treat it as an optional escalation.** It is the most robust option (XCTest is immune to Device Hub HID shadowing, it reads WKWebView content, it supports physical devices, and it claims devices across worktrees), but it brings Node 22, a daemon, and an XCUITest runner build. loupe can detect `agent-device` on PATH and suggest it, or delegate to it, when host HID is shadowed and healing isn't allowed, when the tree contains remote content, or for physical devices. Copy its ideas rather than its code: worktree-scoped device claims (a lock file per UDID is enough for loupe), typed refusals with `dispatched: yes|no`, and the "remote content means use XCTest" rule.

**Don't depend on serve-sim.** Use it only for human viewing: `loupe watch` can print a `npx serve-sim --detach -q --port <free>` hint. On this machine T3 Code already shows the device panel through agent-device.

**Don't depend on MobileBuildMCP's UI automation** (per-call AXe spawns, uncertain iOS 26 HID path, telemetry by default).

### Driving builds

Reimplement a thin `xcodebuild` driver in loupe, following MobileBuildMCP's recipe (MIT; attribute it if regexes are copied):

- Argv: `-workspace|-project`, `-scheme`, `-configuration Debug`, `-destination 'platform=iOS Simulator,id=<UDID>'`, `-derivedDataPath <per-worktree scoped path>`, `-skipMacroValidation`, `-collect-test-diagnostics never`, `-resultBundlePath <tmp>.xcresult` for tests, `COMPILER_INDEX_STORE_ENABLE=NO` for agent builds. **Add `-jobs 4` by default** (configurable), which MobileBuildMCP lacks and this host requires. Take a global build lock so only one build runs at a time (this host already uses `flock /tmp/fd-build.lock`; loupe could honor a configurable lock path).
- Parse: port the stage and diagnostic regexes from `src/utils/xcodebuild-line-parsers.ts` and the error and warning extraction. Return only the first N deduplicated `file:line:col: error:` diagnostics plus the log path, never the raw log. Tests: `xcrun xcresulttool get test-results summary --compact` and `… tests`.
- Resolve the app path from `-showBuildSettings -json` (`TARGET_BUILD_DIR` + `WRAPPER_NAME`) and the bundle id from `PRODUCT_BUNDLE_IDENTIFIER`, then `simctl install` and `simctl launch --terminate-running-process`.
- Skip: xcodemake, LLDB tools, scaffolding, the Xcode IDE bridge and coverage. MobileBuildMCP can still be recommended alongside loupe for people who want those.

### Minimal command set for agents (CLI, mirrored 1:1 as MCP tools)

| Command | Does | Backing |
|---|---|---|
| `loupe build [--scheme] [--sim <udid>]` | Build for the simulator; structured errors (file, line, message) and log path | xcodebuild driver (`-jobs 4`, scoped DerivedData, lock) |
| `loupe test [--only <id>]` | Build and test; pass/fail counts and failing test messages from the xcresult | xcodebuild plus xcresulttool |
| `loupe run [--relaunch] [--arg …] [--env …]` | Ensure the simulator is booted (and heal only if loupe booted it), install, launch; start log capture | simctl plus BaguetteKit boot/heal |
| `loupe ui [--all] [--since <hash>]` | Compact AX snapshot with `@eN` refs and a screen hash | BaguetteKit AX plus loupe refs |
| `loupe tap <@ref\|"label"\|x,y> [--settle]` | Real touch at the element's live center; settle diff | BaguetteKit HID plus loupe settle |
| `loupe fill <@ref\|"label"> <text>` | Focus, clear, type or paste, read back | baguette `fill` contract |
| `loupe swipe <up\|down\|left\|right> [--until <selector>]` and `loupe button <home\|lock>` | Scroll and navigate | BaguetteKit HID |
| `loupe wait <text\|absent <sel>\|stable> [--timeout]` | Wait on a condition instead of sleeping | loupe settle plus AX |
| `loupe screenshot [path]` | PNG evidence | framebuffer, with simctl fallback |
| `loupe logs [--since launch] [--errors]` | App log lines and crash report since launch | `log stream` capture plus DiagnosticReports |
| `loupe verify --expect "<text or selector>" …` | One-shot final pass: run, wait for settle, assert expectations, screenshot, logs, crash check, then a JSON verdict; shuts down the simulator if loupe booted it | composite of the above |

Keep `openurl`, `appearance` and `location` as thin `simctl` passthroughs only if agents ask for them. Don't expose streaming, recording, camera, Duo or plugins in v1.
