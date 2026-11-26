# loupe: design (v0.1)

loupe is an iOS/iPadOS dev kit for coding agents. It renders an app's real
screens in about two seconds, without the iOS Simulator, so an agent can
edit → render → read → fix in a tight loop, then finish with one Simulator pass.

Source studies of the tools loupe builds on are in `docs/sources/`.

## Layers

1. **Render host (default, v0.1).** The app's real iOS device build runs as a
   headless Mac Catalyst process: Mach-O platform retag + ad-hoc signing +
   an injected `LoupeRuntime.dylib` (approach and much code forked from
   simless, Apache-2.0; see NOTICE). Screens are *fixtures*: a SwiftUI view or
   a UIKit view controller in a fixed example state. Output is a compact
   accessibility tree (default) and optionally a PNG.
2. **Patch reload (v0.1).** `loupe reload` compiles only the edited
   declarations plus the views between a fixture and the edit into a dylib
   (`@testable import App`) that the host loads (~2 s). Falls back to a full
   build when a patch can't express the edit.
3. **Live hot reload in the Simulator (v0.2).** Headless driver for
   InjectionNext's in-app client (protocol v4001), no InjectionNext.app.
4. **Simulator verify (v0.2).** One final pass on a real Simulator (build, run,
   a11y tree, taps, screenshot), via BaguetteKit or agent-device.
5. **Sketch mode (later).** Kiln interpreter for zero-compile throwaway mockups.

## What loupe changes vs simless

- **No app source edits.** The render server and fixture registry live in the
  injected runtime; fixtures live in `Loupe/` and are compiled into a dylib
  that the runtime loads. Works for SwiftUI `@main App` *and* UIKit
  `AppDelegate`/`SceneDelegate` apps.
- **UIKit fixtures.** `r.add("Name") { UIViewController }` next to SwiftUI views.
- **Projects.** `.xcodeproj` and `.xcworkspace` (CocoaPods / multi-project).
- **Devices.** iphone, iphone-small, iphone-max, ipad, plus landscape.
- **Safety and resources.** Unix socket with 0600 permissions instead of open
  TCP; `-jobs 4` by default; one build at a time per machine (lock file);
  no test-host prewarm unless asked.
- **Agents.** One skill for Claude Code, Codex, Cursor, Antigravity and other
  agents that read `SKILL.md` / `AGENTS.md`.

## CLI (v0.1)

```
loupe init                     # add Loupe/Fixtures.swift + .loupe.json (no app edits)
loupe doctor                   # check Xcode, macOS, project settings
loupe up                       # build (Debug, -jobs 4) and start the headless host
loupe render <fixture|all> [--device iphone|iphone-small|iphone-max|ipad] [--landscape]
                           [--dark] [--text-size xs…ax5] [--locale de] [--png <path>] [--json]
loupe reload [--render <fixture>]   # after edits: patch and re-render (~2 s)
loupe act <fixture> tap "<label>" | type "<label>" "<text>" | swipe up|down|left|right
loupe list                     # fixtures, incl. #Preview-derived ones
loupe down                     # stop the host
loupe skill install [--all|--claude|--codex|--cursor|--agy]
```

## Repo layout

```
Package.swift        # macOS executable `loupe`
Sources/loupe/       # CLI (forked from simless, renamed, extended)
Runtime/             # LoupeRuntime.dylib sources (injected into the app)
Templates/           # files `loupe init` writes (Fixtures.swift, config)
skills/loupe/        # SKILL.md + references, one source for every agent
install.sh           # one-line install: build CLI, install skill
docs/                # design, getting started, sources/
vendor/              # upstream tools as pinned git submodules (read-only)
Examples/            # demo apps (SwiftUI and UIKit)
```

## Constraints while developing on a 16 GB Mac

16 GB shared machine. One build at a time: wrap every build in
`flock /tmp/loupe-build.lock …`; `swift build -j 4`, `xcodebuild -jobs 4`.
Never touch simulators loupe did not create.
