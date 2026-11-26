# Getting started

This guide takes an existing iOS app from nothing to a working render loop. It takes a few minutes plus one
Debug build of your app.

## 1. Requirements

- A Mac with Apple Silicon (M1 or later), macOS 15 or later.
- Xcode 26 or later, selected: `xcode-select -p` should print a path inside `Xcode.app`. If it prints
  `/Library/Developer/CommandLineTools`, run `sudo xcode-select -s /Applications/Xcode.app`.
- An iOS app project (`.xcodeproj` or `.xcworkspace`) that builds for a device. No signing identity,
  provisioning profile or Simulator runtime is needed.

## 2. Install

```sh
curl -fsSL https://raw.githubusercontent.com/Lxvi101/loupe/main/install.sh | bash
```

or from a clone:

```sh
git clone https://github.com/Lxvi101/loupe.git && cd loupe && ./install.sh
```

The installer:

1. checks macOS, Apple Silicon and the Xcode version;
2. clones loupe into `~/.loupe/src` (from a clone, `~/.loupe/src` becomes a link to it);
3. fetches only the `vendor/` submodules the build needs;
4. builds `swift build -c release -j 4 --product loupe` (one build at a time; it waits for
   `/tmp/loupe-build.lock`);
5. copies `loupe` to `~/.local/bin` and warns if that folder isn't on your `PATH`;
6. installs the agent skill for each agent it finds (see the README's "Supported agents").

Re-run it to update. Other options: `--skills-only`, `--agents claude,codex,cursor,agy,gemini`, `--uninstall`,
`--dry-run`. It never uses sudo.

## 3. Set up your app

In the app's repository:

```sh
loupe doctor
loupe init
```

`loupe doctor` checks Xcode, macOS and the project's Debug settings (`ENABLE_TESTABILITY` and
`ENABLE_DEBUG_DYLIB` must be on, which is Xcode's default). `loupe init` finds the project and scheme, then writes:

- `.loupe.json`: project, scheme and options. Commit it.
- `Loupe/Fixtures.swift`: your fixtures. Commit it.

It changes no app sources and no project files. `Loupe/` is compiled by loupe into its own dylib, separate from
your targets; don't add it to a target.

For CocoaPods, open the workspace's folder (run `pod install` first). For XcodeGen or Tuist, generate the project
before `loupe init`.

## 4. Your first fixture

A fixture is a name and a closure that returns one screen in a fixed state. loupe compiles the file with
`@testable import <YourApp>`, so internal types are visible.

### SwiftUI

```swift
#if LOUPE_FIXTURES
import SwiftUI

@MainActor
func loupeFixtures(_ r: LoupeRegistry) {
    r.add("Settings") { SettingsView(store: SettingsStore(notifications: true, theme: .system)) }
    r.add("Notes.empty") { NavigationStack { NotesView(notes: []) } }
    r.add("Notes.long") {
        NavigationStack {
            NotesView(notes: (1...30).map { Note(id: "\($0)", title: "Note number \($0) with a long title",
                                                 date: Date(timeIntervalSince1970: 1_767_225_600)) })
        }
    }
}
#endif
```

### UIKit

```swift
#if LOUPE_FIXTURES
import UIKit

@MainActor
func loupeFixtures(_ r: LoupeRegistry) {
    r.add("Inbox") {
        let vc = InboxViewController(service: StubMailService(messages: SampleMail.messages))
        return UINavigationController(rootViewController: vc)
    }
    r.add("Profile") {
        let vc = UIStoryboard(name: "Main", bundle: .main)
            .instantiateViewController(identifier: "Profile") as! ProfileViewController
        vc.user = .sample
        return vc
    }
}
#endif
```

SwiftUI and UIKit fixtures can sit in the same function.

Keep fixtures deterministic: fixed dates and IDs, no network (the host blocks it), in-memory stores, data
passed in rather than loaded. More patterns: [skills/loupe/references/fixtures.md](../skills/loupe/references/fixtures.md).

## 5. Build and render

```sh
loupe up                 # Debug device build with -jobs 4, then starts the hidden host
loupe list               # your fixtures plus ones derived from #Preview blocks
loupe render Settings
```

The first `loupe up` is a full build of your app and takes as long as a normal Debug build. Later ones are
incremental.

A render prints the screen's accessibility tree:

```
Settings · light · iphone 402×874 · 131 ms
  header  "Settings"                    @16,119 133×41
  switch  "Push notifications" = "1"    @16,208 370×58
  button  "Sign out" #settings.signOut  @16,544 370×52
  issues: none
```

Each line is role, label, value, identifier and frame in points. `issues` lists automatic checks: missing labels,
tap targets under 44 pt, overlap, clipping. How to read it:
[skills/loupe/references/output.md](../skills/loupe/references/output.md).

## 6. iPhone and iPad

```sh
loupe render Settings --device iphone-small            # 375×667, the tightest iPhone
loupe render Settings --device iphone-max              # 440×956
loupe render Settings --device ipad                    # 820×1180, regular width
loupe render Settings --device ipad --landscape
loupe render Settings --dark --text-size ax3 --locale de
loupe render all --png /tmp/loupe/                     # every fixture, with PNGs
```

Each render prints the traits it applied (size classes, safe area, scale), so you can tell a layout problem
from a wrong flag.

## 7. The reload loop

Edit a view, then:

```sh
loupe reload --render Settings
```

`reload` compares your sources with the last build, compiles the changed declarations plus the views between
the fixture and the edit into a dylib, loads it into the running host and renders (about 2 s). If an edit can't
be patched (a stored property, a changed signature, an extension of a system type, many files at once), it runs a
full build by itself.

Run `loupe up` yourself after changing project settings, packages, Info.plist, assets or fonts, and once before
you call the work done, since a patch compiles only the files it touches.

`loupe act` taps and types in a fixture and prints the tree afterwards:

```sh
loupe act Login type "Email" "a@b.co" tap "Sign in"
```

When you're done, `loupe down` stops the host (it also exits by itself after 30 idle minutes).

## 8. Finish in the Simulator

loupe runs your code on the Mac's Catalyst frameworks, so a few things differ from an iPhone: text is 2–4% wider,
`List` rows are slightly taller, and the process idiom is iPad. Before shipping a UI change, run the app once in
the Simulator and look at the screens you changed. `loupe verify` will automate this pass in v0.2.

## 9. Use it from an agent

The installer put the skill where your agents look. Ask the agent to build or change a screen; it should add a
fixture, use `loupe reload --render`, check the device variants, and finish with a Simulator pass. To install the
skill into a repository so teammates get it:

```sh
~/.loupe/src/scripts/install-skills.sh --project . --agents all,agents-md
```

## Troubleshooting

| Problem | What to do |
|---|---|
| `xcodebuild` not found or Command Line Tools selected | Install Xcode 26+, `sudo xcode-select -s /Applications/Xcode.app`. |
| `loupe: command not found` | Add `~/.local/bin` to `PATH` (`export PATH="$HOME/.local/bin:$PATH"` in `~/.zshrc`). |
| `loupe init` finds several projects | Pick one when asked, or set it in `.loupe.json`. |
| Build fails only under loupe | loupe builds for a device, not the Simulator. Code under `#if targetEnvironment(simulator)` takes the device branch. |
| Reload can't patch | `loupe doctor`; Debug needs `ENABLE_TESTABILITY` and `ENABLE_DEBUG_DYLIB`. |
| Render shows a spinner or empty list | The screen loads data asynchronously. Give the fixture loaded data. |
| Images missing | Remote images don't load (no network in the host). Use asset-catalog images in fixtures. |
| iPad layout on an iPhone canvas | The app branches on `UIDevice.current.userInterfaceIdiom`, which is `.pad` in the host. Prefer size classes. |
| Host crashes at start | App startup code needs something the Mac process lacks (app groups, keychain access groups, an SDK). Read `LOUPE_HOST` (set to `1` in the host) to skip that setup. |
| Waits on a lock | Another build is running. loupe runs one build at a time on purpose. |

More: [skills/loupe/references/troubleshooting.md](../skills/loupe/references/troubleshooting.md).
