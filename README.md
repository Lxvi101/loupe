# loupe

loupe is an iOS/iPadOS dev kit for coding agents. It renders your app's real screens in about two seconds,
without the iOS Simulator, so an agent can work in a tight loop: edit, render, read, fix. It finishes with one
pass on a real Simulator.

- **Real screens.** Your app's own iOS build runs as a hidden Mac Catalyst process. Screens are *fixtures*: a
  SwiftUI view or a UIKit view controller in a fixed example state.
- **Text first.** Each render prints a compact accessibility tree (role, label, value, identifier, frame) and
  automatic layout and accessibility checks. A PNG only when you ask for one.
- **Patch reload.** After an edit, `loupe reload` compiles only what changed into a small dylib and re-renders.
- **No app edits.** Fixtures live in `Loupe/`, outside your targets. Works for SwiftUI `@main App` and UIKit
  `AppDelegate`/`SceneDelegate` apps, `.xcodeproj` and `.xcworkspace`.
- **One skill for every agent.** Claude Code, Codex, Cursor, Antigravity and Gemini CLI read the same `SKILL.md`.

Status: v0.1, in development. The design is in [docs/design.md](docs/design.md).

## Why

Coding agents usually check UI by building for the Simulator, installing, launching and taking a screenshot.
That costs tens of seconds per check and gigabytes of memory per Simulator, and it gets worse with every agent
running in parallel.

loupe builds on [simless](https://github.com/abacusai/simless), which showed that a retagged iOS device build
runs fine as a hidden Mac process. **These are simless's numbers, measured upstream** (production SwiftUI app,
about 280 Swift files, M2 Pro, 32 GB). loupe's own measurements will replace them once v0.1 runs end to end.

| Upstream measurement (simless) | Simulator per agent | simless |
|---|---|---|
| Edit → verified screen, 1 agent | 21.9 s | 2.2 s |
| Edit → verified screen, 5 agents in parallel | 37.4 s | 2.2 s |
| Memory held by 5 agents | 11.2 GB, 1,071 processes | 0.15 GB, 6 processes |

Source: [simless README, "Results"](https://github.com/abacusai/simless#results) and [docs/benchmarks.md](https://github.com/abacusai/simless/blob/main/docs/benchmarks.md) (vendored at `vendor/simless`).

loupe changes what an agent-facing tool on a shared machine needs: no edits to app sources, UIKit fixtures,
workspaces, iPad and landscape canvases, a private Unix socket instead of open TCP, `-jobs 4` and one build at a
time by default, and a skill that works across agents.

## Quick start

Needs an Apple Silicon Mac, macOS 15 or later, and Xcode 26 or later.

```sh
# 1. Install the CLI and the agent skill
curl -fsSL https://raw.githubusercontent.com/Lxvi101/loupe/main/install.sh | bash

# 2. In your app's repository
loupe doctor              # checks Xcode, macOS and the project
loupe init                # adds Loupe/Fixtures.swift and .loupe.json; no app sources change
```

3. Add a fixture to `Loupe/Fixtures.swift`:

```swift
@MainActor
func loupeFixtures(_ r: LoupeRegistry) {
    r.add("Settings") { SettingsView(store: .fixture) }                   // SwiftUI
    r.add("Inbox") { UINavigationController(rootViewController: InboxViewController()) }  // UIKit
}
```

```sh
# 4. Build once, then render
loupe up
loupe render Settings
loupe render Settings --device ipad --dark

# 5. After each edit
loupe reload --render Settings
```

Then tell your agent to work on a screen. The skill teaches it this loop. Full walkthrough:
[docs/getting-started.md](docs/getting-started.md).

## How it works

```
 agent ──► loupe CLI ──────────────────────────────────────────────────────────────┐
             │ 1. xcodebuild, Debug, generic/platform=iOS, unsigned, -jobs 4       │
             │ 2. clone the .app, retag every Mach-O: platform iOS (2) → Catalyst (6),
             │    ad-hoc sign, own bundle id per worktree                          │
             │ 3. posix_spawn the app with DYLD_INSERT_LIBRARIES=LoupeRuntime.dylib │
             ▼                                                                     │
   ┌───────────── render host: your app, hidden, one per worktree ─────────────┐  │
   │ LoupeRuntime: render server on a 0600 Unix socket, headless windowing,     │  │
   │   network/permission guards, keychain and temp-dir isolation, touch input │  │
   │ fixtures dylib (Loupe/Fixtures.swift, @testable import App)                │  │
   │   → sceneless UIWindow sized to the device, trait + safe-area emulation    │  │
   │   → accessibility tree (+ PNG on request) back over the socket            │◄─┘
   └────────────────────────────────────────────────────────────────────────────┘
             ▲
             │ loupe reload: changed declarations + the views between fixture and edit
             │ → swiftc -emit-library → retag + sign → dlopen in the host (~2 s)
```

Details and the reasons behind each choice: [docs/architecture.md](docs/architecture.md).

## Layers and roadmap

| Layer | What it does | Status |
|---|---|---|
| 1. Render host | The app's device build as a headless Catalyst process; fixtures; a11y tree and PNG | v0.1 |
| 2. Patch reload | `loupe reload` compiles the edited declarations into a dylib the host loads | v0.1 |
| 3. Live hot reload in the Simulator | Headless driver for InjectionNext's in-app client (protocol v4001) | planned, v0.2 |
| 4. Simulator verify | One final pass on a real Simulator: build, run, a11y tree, taps, screenshot | planned, v0.2 |
| 5. Sketch mode | Kiln interpreter for zero-compile throwaway mockups | later |

## CLI (v0.1)

```
loupe init                     # add Loupe/Fixtures.swift + .loupe.json (no app edits)
loupe doctor                   # check Xcode, macOS, project settings
loupe up                       # build (Debug, -jobs 4) and start the headless host
loupe render <fixture|all> [--device iphone|iphone-small|iphone-max|ipad] [--landscape]
                           [--dark] [--text-size xs…ax5] [--locale de] [--png <path>] [--json]
                           [--network replay|record|allow|block] [--settle finish|off|<ms>]
                           [--frames 0,80,160,320]
loupe sim status|boot|shutdown|reset   # loupe's one shared iOS Simulator device
loupe calibrate [--update]               # mac vs sim diff per screen; --update regenerates Styles/ios-<ver>.json
any command: --backend sim|mac
loupe reload [--render <fixture>]   # after edits: patch and re-render (~2 s)
loupe act <fixture> tap "<label>" | type "<label>" "<text>" | swipe up|down|left|right
loupe list                     # fixtures, incl. #Preview-derived ones
loupe down                     # stop the host
loupe skill install [--all|--claude|--codex|--cursor|--agy]
```

- **Backends:** `sim` (default when an iOS simulator runtime is installed) renders in one shared iOS
  Simulator device named "loupe", with iOS's own controls and text: use it for "does it look right".
  `mac` renders the app as a hidden Mac Catalyst process: faster and many side by side, for quick layout checks.
  loupe creates its device once, never touches other simulators, boots it headless and shuts it down after
  20 idle minutes.
- **Network:** responses replay from `Loupe/Network/` (one JSON + body file per request, auth headers
  redacted); misses fail fast and are listed in the render's issues. `--network record` fetches and saves,
  `allow` fetches without saving, `block` blocks everything. Set the default with `"network"` in `.loupe.json`.
- **Animations:** `settle: finish` (default) renders the end state of on-appear animations; `--frames 0,100,200`
  writes one PNG per time after mount on frozen animation time, so each frame lands exactly on its time (UIKit
  springs, Core Animation and SwiftUI); `--settle <ms>` waits longer.
- **iOS style pack (Mac backend, default on, `--ios-style off`):** iOS's system colours from a table
  `loupe calibrate --update` generates in the simulator (`Styles/ios-<version>.json`), no font smoothing, iOS's
  inset-grouped table margins. `loupe calibrate` reports how far Mac renders are from the simulator's per screen.
- **Language:** the app's development region unless `"locale"` / `"region"` in `.loupe.json` or `--locale`
  say otherwise; up to two language hosts stay up, so switching doesn't relaunch.
- **Pixels:** PNGs at the device's native scale (1206×2622 for the iPhone 17 Pro canvas), always sRGB
  (both backends; `--color-space p3` for wide gamut).

## Supported agents

The skill is one folder, [`skills/loupe`](skills/loupe), in the open
[Agent Skills](https://agentskills.io/specification) format. `install.sh` (or `loupe skill install`) links it
where each agent looks:

| Agent | User install | Repo install (`--project <dir>`) |
|---|---|---|
| Claude Code | `~/.claude/skills/loupe` | `.claude/skills/loupe` |
| OpenAI Codex CLI | `~/.agents/skills/loupe` | `.agents/skills/loupe` |
| Cursor | `~/.agents/skills/loupe` | `.agents/skills/loupe` |
| Gemini CLI | `~/.agents/skills/loupe` | `.agents/skills/loupe` |
| Google Antigravity (`agy`) | `~/.gemini/config/skills/loupe` | `.agents/skills/loupe` |
| Anything that reads `AGENTS.md` | prints a snippet to paste | managed block in `AGENTS.md` (`--agents agents-md`) |

User installs are symlinks into `~/.loupe/src`, so updating loupe updates the skill. Repo installs are copies,
so teammates get the files. Sources for each path are cited in
[`scripts/install-skills.sh`](scripts/install-skills.sh).

```sh
./install.sh --skills-only                          # skill only, for the agents found on this Mac
./install.sh --skills-only --agents claude,codex    # chosen agents
scripts/install-skills.sh --project ~/src/MyApp --agents all,agents-md   # commit it with the repo
./install.sh --uninstall
```

## Credits

loupe stands on the work below. Each project is a pinned git submodule in [`vendor/`](vendor) (read-only), and
each has a source study in [docs/sources/](docs/sources/README.md).

| Project | License | What loupe uses from it |
|---|---|---|
| [simless](https://github.com/abacusai/simless) (Abacus.AI) | Apache-2.0; `Templates/` MIT-0 | The base of the engine, forked with attribution (see `NOTICE`): Mach-O retag to Catalyst, ad-hoc signing, injected runtime (interposers, headless windowing, network and permission guards, touch injection), render and a11y tree, layout checks, shadow-module patch reload, `#Preview` fixtures. The skill text started from its MIT-0 `SKILL.md`. |
| [InjectionNext](https://github.com/johnno1962/InjectionNext) (John Holdsworth) | MIT | v0.2: its in-app client and protocol v4001 for live hot reload in the Simulator, driven headlessly; its one-file compile and link recipe. |
| [HotReloading](https://github.com/johnno1962/HotReloading) (John Holdsworth) | MIT | Reference for function interposing (fishhook rebinding, vtable patching) and its limits. Not linked. |
| [Inject](https://github.com/krzysztofzablocki/Inject) (Krzysztof Zabłocki) | MIT | v0.2: the UI refresh contract apps already use (`@ObserveInjection`, `.enableInjection()`, `INJECTION_BUNDLE_NOTIFICATION`). |
| [Kiln](https://github.com/haplollc/Kiln) (Haplo) | MIT | Later: the SwiftUI interpreter behind a zero-compile sketch mode. |
| [swiftui-render](https://github.com/olliewagner/swiftui-render) | MIT | Ideas: a persistent UIKit host that `dlopen`s each edit, an `@_cdecl` factory as the ABI boundary, `drawHierarchy` at a fixed scale. |
| [SimRun](https://github.com/unixzii/SimRun) (Cyandev) | MIT | Studied as a possible opt-in, SIP-off high-fidelity backend; ideas for per-instance isolation and device metrics. Not used in v0.1. |
| [baguette](https://github.com/tddworks/baguette) (tddworks) | Apache-2.0 | v0.2: BaguetteKit for the Simulator pass (host HID input, framebuffer screenshots, accessibility tree). |
| [serve-sim](https://github.com/EvanBacon/serve-sim) (Evan Bacon) | Apache-2.0 | v0.2 ideas: the frames-quiet settle detector and strict element-ref rules. |
| [agent-device](https://github.com/callstack/agent-device) (Callstack) | MIT | v0.2: optional fallback for the Simulator pass (XCTest-based input); worktree-scoped device claims as an idea. |
| [MobileBuildMCP](https://github.com/getsentry/MobileBuildMCP) (Sentry, formerly XcodeBuildMCP) | MIT | v0.2: the `xcodebuild` argument and log-parsing recipe for Simulator builds. |

simless credits [KIF](https://github.com/kif-framework/KIF) for enabling in-process accessibility automation;
loupe inherits that technique.

## License

Apache-2.0, see [LICENSE](LICENSE). Code forked from simless keeps its copyright and is listed in
[NOTICE](NOTICE). Vendored projects keep their own licenses.
