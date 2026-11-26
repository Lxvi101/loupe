# Troubleshooting

Start with `loupe doctor`. It checks macOS, Apple Silicon, the selected Xcode, the project, and the build
settings loupe relies on, and says what to change.

## Setup

| Problem | Cause and fix |
|---|---|
| `xcodebuild` not found / Command Line Tools selected | Install Xcode 26+ and ask the user to run `sudo xcode-select -s /Applications/Xcode.app`. Don't run sudo yourself. |
| Several projects found | Pass the one to use when `loupe init` asks, or set it in `.loupe.json`. |
| Wrong scheme | Set the scheme in `.loupe.json`. The scheme must build the app target for `generic/platform=iOS`. |
| CocoaPods project | Use the `.xcworkspace`; run `pod install` first if `Pods/` is missing. |
| XcodeGen / Tuist project | Generate the project first (`xcodegen`, `tuist generate`), then `loupe init`. |

## Building

| Problem | Cause and fix |
|---|---|
| Compile error only in loupe's build | loupe builds for a **device** (not the Simulator). Code under `#if targetEnvironment(simulator)` takes the device branch; Simulator-only binary dependencies don't link. |
| A package has no iOS device slice | Rare. The dependency must support iOS devices; loupe can't render without it. |
| Build waits on a lock | Another build holds the machine-wide lock. Wait; don't start a second build. |
| Disk full | Ask the user before deleting caches. `loupe down` stops hosts. |

## Reload

| Problem | Cause and fix |
|---|---|
| "patch can't cover this edit", then a full build | Expected for stored-property, signature, extension or many-file changes. |
| Patch compile error that the full build doesn't have (for example "ambiguous use") | Run `loupe up`; the patch's shadow copy hit an edge case. |
| `reload` succeeds but the render didn't change | The fixture doesn't use the edited code path, the edit is in a file outside the app target and its local packages, or a `#Preview` fixture was regenerated under another name (`loupe list`). Run `loupe up` to rule out a stale patch. |
| `ENABLE_TESTABILITY` / `ENABLE_DEBUG_DYLIB` off | Patches need both in Debug (Xcode's defaults). Ask before changing project settings. |

## Rendering

| Problem | Cause and fix |
|---|---|
| Spinner or empty state instead of content | Data loads asynchronously (`.task`, `onAppear`, `viewDidLoad`). Give the fixture a loaded model. |
| Image missing | A remote URL with no recording in `Loupe/Network` (the render's `issues:` names it; run once with `--network record`), or an asset not in the app target's catalog. |
| `network: GET … not recorded` | The screen loaded a URL that has no recording. `--network record` fetches and saves it (commit `Loupe/Network`); `--network allow` fetches without saving; or pass the data into the fixture instead. |
| `still animating after 1.5 s` | Something keeps moving (a timer-driven animation, an endless transition). Check it with `--frames 0,250,500,1000`; ignore it if the motion is intended. |
| Wrong language | The host uses the app's development region; set `locale` in `.loupe.json` or pass `--locale`. |
| Wrong accent color | The app sets its tint at runtime in a place the fixture skips (for example a scene delegate). Apply `.tint(...)` in the fixture. |
| Custom font looks like the system font | Font file not in the app bundle or not listed in `UIAppFonts`. |
| Layout uses the iPad branch on an iPhone canvas | App code checks `UIDevice.current.userInterfaceIdiom` or `UIScreen.main`. The host's idiom is iPad. Prefer size classes; mention the difference in your report. |
| `window?.windowScene` is nil, `connectedScenes` empty | Fixtures have no scene. Guard the code path. |
| Text wraps one word earlier than in the Simulator | Mac text is 2–4% wider. Confirm borderline cases in the Simulator pass. |

## Host crashes

loupe prints the first frames of the crash and restarts the host.

- Frames in your code: fix the bug (often a force unwrap on data the fixture didn't provide).
- Frames only in SwiftUI or UIKit: a Mac-only framework difference (SwiftUI `Stepper` under the phone idiom is a
  known one). Check that screen in the Simulator and say so in your report.
- Crash at host start, before any render: app startup code fails on the Mac (keychain access groups, app groups,
  a missing entitlement, a third-party SDK). If the app reads `LOUPE_HOST` from the environment, it can skip such
  setup when it is `1`; suggest that to the user rather than adding it unasked.

## When to give up on loupe for a screen

Use the Simulator directly for: system sheets (photo picker, share targets, permission prompts, StoreKit),
widgets, App Clips, watch apps, web views that need the network, Metal-heavy screens, and anything that depends
on push, iCloud or real app groups.

## Simulator backend

| Symptom | Fix |
|---|---|
| `this worktree's host isn't prepared for the simulator` | Run `loupe up` (each backend builds separately). |
| First render after a while takes ~30 s | loupe's simulator was shut down after 20 idle minutes and boots again (~11 s) before the app launches. |
| `no iOS Simulator runtime is installed` | Install one in Xcode > Settings > Components, or use `--backend mac`. |
| Memory is tight | `loupe sim shutdown` frees the device (1.5–3 GB); it boots again on the next render. |
| Mac render colours or margins look off next to the simulator | Check `loupe calibrate <F>`; after an Xcode or iOS update run `loupe calibrate --update` to regenerate the colour table. `--ios-style off` shows the Mac's own look. |
