---
name: loupe
description: Render an iOS/iPadOS app's real screens headlessly in about 2 seconds with the `loupe` CLI (no iOS Simulator) and read them back as an accessibility tree or PNG. Use it whenever you build or change iPhone or iPad UI in SwiftUI or UIKit, make a mockup or preview of a screen, fix a layout bug (clipping, truncation, overlap, safe areas, dark mode, Dynamic Type, iPad or landscape layout), or need to answer "does this screen look right?". Use it instead of booting the Simulator for every check; finish with one Simulator pass.
license: Apache-2.0
compatibility: macOS on Apple Silicon with Xcode 26 or later. The project must be an iOS app (.xcodeproj or .xcworkspace) that builds for a device.
---

# iOS/iPadOS UI work with `loupe`

`loupe` runs the app's real iOS build as a hidden Mac Catalyst process (the "host"). It mounts one screen at a
time from a **fixture** (a SwiftUI view or a UIKit view controller with fixed example data) and prints the
screen's accessibility tree. After an edit, `loupe reload` compiles only what changed and re-renders in about 2 s.
No Simulator boots and no window opens.

Do not boot the Simulator to check each edit. Use loupe for the loop, and use a Simulator once at the end.

## 1. Set up (once per repo)

```sh
loupe doctor          # Xcode, macOS, project settings; fix what it reports
loupe init            # writes Loupe/Fixtures.swift and .loupe.json; never edits app sources
loupe up              # Debug device build (-jobs 4) + start the host; first build takes minutes
loupe list            # fixtures, including ones derived from #Preview blocks
```

- `Loupe/Fixtures.swift` is **not** part of any app target. loupe compiles it into its own dylib and adds
  `@testable import <App>` itself, so internal app types are visible. Do not add it to a target in Xcode.
- If `.loupe.json` exists, setup is done: start with `loupe up` (or go straight to `loupe reload`).
- loupe needs no signing, certificates or provisioning. If something asks for them, stop and tell the user.

## 2. The loop

1. **Fixture first.** Add or update a fixture for the screen and state you are working on (section 3).
2. **Edit** the view code.
3. **Reload and render:** `loupe reload --render <Fixture>`.
4. **Read the tree** (section 5). Is the expected text there, in the right place, inside the canvas, not overlapping?
5. **Fix and repeat** from step 2.
6. **Check variants** before moving on (section 4): small iPhone, iPad, dark, large text.
7. **Look at pixels** only when the change is visual (color, image, corner, shadow):
   `loupe render <Fixture> --png /tmp/loupe/<Fixture>.png`, then read the image.
8. **Final Simulator pass** once, at the end (section 7).

```sh
loupe reload --render Settings                      # after edits: patch + render (~2 s)
loupe render Settings --device ipad --landscape     # another device, no rebuild
loupe render all                                    # every fixture, default device
loupe act Login type "Email" "a@b.co" tap "Sign in" # interact, then print the tree
loupe render Settings --json                        # machine-readable output
loupe down                                          # stop the host when you are done
```

`loupe reload` patches the edited declarations plus the views between each fixture and the edit. When a patch
can't express an edit (stored properties, signatures, extensions of system types, many files), it runs a full
build by itself. That is expected; wait for it. Compiler errors point at your real `file:line`.

## 3. Fixtures

A fixture is a name plus a closure that returns a SwiftUI view or a `UIViewController` in one fixed state.
`Loupe/Fixtures.swift`:

```swift
#if LOUPE_FIXTURES
import SwiftUI
import UIKit

@MainActor
func loupeFixtures(_ r: LoupeRegistry) {
    // SwiftUI
    r.add("Settings") { SettingsView(store: .fixture) }
    r.add("NoteList.empty") { NoteListView(notes: []) }
    r.add("NoteList.long") { NoteListView(notes: .fixture(count: 40, longTitles: true)) }

    // UIKit: return the view controller; wrap it yourself if it expects a navigation bar
    r.add("Inbox") { UINavigationController(rootViewController: InboxViewController(items: .fixture)) }
    r.add("Profile.storyboard") {
        UIStoryboard(name: "Main", bundle: .main).instantiateViewController(identifier: "Profile")
    }
}
#endif
```

Rules:

- **One fixture per state that matters:** normal, empty, loading, error, long content, signed out. Name them
  `Screen.state`. When you add or change a screen, add or update its fixtures in the same change.
- **Deterministic data only.** Fixed dates (`Date(timeIntervalSince1970: 1_767_225_600)`), fixed IDs, no
  `Date()`, `UUID()` or random values in anything visible. Reuse the project's preview or test data if it has some.
- **Network is replayed, not live.** `URLSession` (shared or own sessions, `AsyncImage`) is served from
  recordings in `Loupe/Network/`. A request with no recording fails at once and shows up in `issues:` as
  `network: GET https://… not recorded`. Record it once with `loupe render <F> --network record` (needs the real
  server), commit the files, and later renders replay them. Prefer passing data in; record only what the screen
  really loads (images, a feed). No real accounts: auth headers are redacted in recordings, but don't record
  personal data.
  Use in-memory stores (`ModelConfiguration(isStoredInMemoryOnly: true)`, an in-memory Core Data stack).
- **Hand the view its state.** Inject models through the initializer or `.environment(...)` /
  `.environmentObject(...)`. A view that loads in `.task` or `viewDidLoad` should get a view model that is
  already loaded, or the render shows the loading state.
- **UIKit:** build the controller the way the app does (init, storyboard, or nib). Set its data before returning
  it. To render a bare `UIView`, put it in a plain `UIViewController`.

More patterns (SwiftData, Core Data, environment objects, navigation stacks, sheets, cells):
[references/fixtures.md](references/fixtures.md).

## Backends: sim and mac

- `--backend sim` (the default when an iOS simulator runtime is installed): fixtures render inside loupe's
  one shared iOS Simulator device, with iOS's real controls, fonts and colors. Use it to answer "does it look
  right", and for the final check of a screen.
- `--backend mac`: the app runs as a hidden Mac process. Faster to start, several agents at once. Its iOS style
  pack (on by default) gives it iOS's colours and table margins, but controls and text still come from macOS
  (SwiftUI toggle rows 6 pt taller, text a little wider and softer). Use it for quick layout iterations.
- `loupe calibrate` shows how far the Mac backend is from the simulator for each screen (frames and pixels).
- Each backend has its own build: run `loupe up --backend mac` once before using `--backend mac`.
- Never create, boot or erase simulators yourself for loupe: it owns one device named "loupe", boots it
  headless when needed and shuts it down after 20 idle minutes. `loupe sim status` shows it; leave the user's
  own simulators alone.

## 4. Devices and variants

| `--device` | Canvas (pt) | Safe area top/bottom | Use for |
|---|---|---|---|
| `iphone` (default) | 402×874 | 62/34 | the main check |
| `iphone-small` | 375×667 | 20/0 | truncation, wrapping, things pushed off screen |
| `iphone-max` | 440×956 | 62/34 | stretched layouts, max widths |
| `ipad` | 820×1180 | 24/20 | regular width: split views, sidebars, wide forms |

Add `--landscape` to any device (phone landscape gets a compact vertical size class). Other switches:
`--dark`, `--text-size xs…ax5`, `--locale de`. Each render prints the traits it applied; check them.
PNGs come out at the device's native pixels (iphone 1206×2622 at 3×, ipad 1640×2360 at 2×).

The host speaks the app's development language unless `.loupe.json` sets `locale` (and `region`).
`--locale de` starts a second host for that language and keeps it, so switching back and forth is instant.

**Animations.** By default (`settle: finish`) loupe renders the end state: animations started on appear
(`withAnimation` in `onAppear`, `UIView.animate` in `viewDidAppear`) land at once. To review motion itself:
`loupe render <F> --frames 0,100,200,400 --png /tmp/loupe/` writes one PNG per time after mount
(`<F>-100.png` …). Animation time is frozen for each frame, so frames land exactly on their times and show
UIKit springs, Core Animation and SwiftUI motion (overshoot included). `--settle 500` waits 500 ms more after the
screen settles (data that arrives late); `--settle off` reads the first frame.

Minimum before you call a screen done:

```sh
loupe render <F>                                  # iphone, light
loupe render <F> --device iphone-small
loupe render <F> --device ipad                    # skip only for iPhone-only apps
loupe render <F> --dark
loupe render <F> --text-size ax3                  # large text
```

Add `--device ipad --landscape` for iPad apps, and `--locale de` for screens with long or translated copy.

## 5. Reading the output

```
Settings · light · iphone 402×874 · 131 ms
  traits: compact/regular size class, idiom pad · scale 3×, safe area top 62 bottom 34
  header  "Settings"                    @16,119 133×41
  switch  "Push notifications" = "1"    @16,208 370×58
  button  "Theme, System"               @32,397 338×34
  button  "Sign out" #settings.signOut  @16,544 370×52
  issues (1):
    ⚠ button "Theme, System" tap target 338×34 is smaller than 44×44
```

- Each line: role, label in quotes, `= value`, `#accessibilityIdentifier`, frame `@x,y w×h` in points on the
  canvas (origin top-left). Roles: `button`, `link`, `header`, `text`, `image`, `field`, `switch`, `adjustable`,
  `search`, `element`.
- Check the expected strings, their order, and their frames. `x + w` past the canvas width means clipped;
  `y + h` past the height means below the fold (fine inside scroll views, a bug for fixed layouts).
- Fix every `issues` entry (missing labels, small tap targets, overlap, clipping, duplicate text) unless the user
  says the design is intended. "No issues" means only the automatic checks passed; read the frames yourself.
- `--json` gives the same data for scripts. Use `--png` only when the tree can't answer the question.

Details, with more examples: [references/output.md](references/output.md).

## 6. When to run a full `loupe up`

`reload` falls back to a full build on its own when it has to. Run `loupe up` yourself when:

- you changed the project or build settings, `Package.swift`/package dependencies, Info.plist, assets, fonts,
  or entitlements;
- you switched branches or pulled many changes;
- the host crashed twice in a row, or renders show stale code after a reload;
- before you report the task as done: `reload` compiles only the patched files, so only `up` proves the whole
  app still builds.

## 7. Final Simulator pass

loupe is fast because it runs on the Mac, so it is close to but not identical with iOS (see section 8). At the end:

1. Build once for the Simulator and run the app on **one** Simulator.
2. Navigate to the screens you changed and check them (accessibility tree and a screenshot).
3. Shut down the Simulator if you booted it.

`loupe verify` will do this in one command (**planned, v0.2**), along with live hot reload in the Simulator
(**planned, v0.2**). Until then use the Simulator tooling your environment provides (for example agent-device,
baguette, or `xcodebuild` + `xcrun simctl`). Never touch a Simulator another agent or the user is using.

## 8. How far to trust a render

A failure (wrong text, an issue, a bad frame) is almost always real; fix it. A clean render is strong evidence,
not proof. Known differences from iOS:

- Text renders 2–4% wider (lines can wrap earlier); `List`/`Form` rows are a few points taller.
- The process idiom is iPad. `UIDevice.current.userInterfaceIdiom` is `.pad`, so code that branches on it takes
  the iPad path. Prefer size classes and trait collections in app code.
- No scene: `view.window?.windowScene` and `UIApplication.shared.connectedScenes` are empty in fixtures.
- Not available: live network by default (it replays `Loupe/Network`), push, iCloud, real app groups, keychain
  sharing, StoreKit products (no test session in the host), system sheets
  (photo picker, share sheet targets, permission prompts).
- Missing custom fonts fall back to system metrics. If text looks wrong, check the font is in the app bundle.

Report what you checked with loupe (fixtures, devices, variants) and what still needs the Simulator.

## 9. Resource etiquette

- **One build at a time.** loupe serializes its own builds with a machine-wide lock. Don't run `xcodebuild`,
  `swift build` or a second `loupe up` alongside it.
- Keep the host running during the loop (it uses about 30 MB); `loupe down` when you finish.
- Don't boot Simulators during the loop. One Simulator for the final pass, then shut it down.
- PNGs are expensive to read. Ask for them only when the tree can't answer.

## 10. Common failures

| Symptom | Fix |
|---|---|
| `no .loupe.json` | Run `loupe init` at the repo root. |
| `fixture not found` | `loupe list` for exact names (they are case-sensitive). |
| Build fails in `loupe up` | It is a Debug **device** build: fix code behind `#if targetEnvironment(simulator)` that only compiles for the Simulator. |
| `reload` says patching is unavailable | `loupe doctor`. Debug needs `ENABLE_TESTABILITY = YES` and `ENABLE_DEBUG_DYLIB = YES` (the defaults). |
| Tree is empty or shows a spinner | The fixture's data loads asynchronously. Pass loaded data in (section 3). |
| Rows missing in a `List`/collection | Same as above; also check the data isn't empty in the fixture. |
| "host crashed" | Read the crash frames it prints. In your code: fix it. Only in SwiftUI/UIKit (for example `Stepper`): check that screen in the Simulator and say so. |
| Image missing | A remote URL with no recording (see `issues:`; `--network record` once) or an asset that isn't in the app target. |
| Text or element missing that should fade in | Rendered with `--settle off`, or the animation is driven by a timer; use the default `settle: finish` or `--settle 800`. |
| Layout differs only on iPhone | Code checks `userInterfaceIdiom` or `UIScreen.main.bounds`. Use size classes or the view's own bounds. |
| Changes don't show up | The fixture doesn't reach the edited code, or the edit is in a file outside the app target or its local packages. Run `loupe up`. |

More: [references/troubleshooting.md](references/troubleshooting.md).
