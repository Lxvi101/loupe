# loupe demo app

A small app whose screens cover common UI patterns: a welcome screen pinned to
the safe areas, a long `List`, wrapping text, a grouped `Form` with platform
controls, text fields, a profile with a `Menu`, and one UIKit screen
(`OrderViewController`, programmatic Auto Layout).

It is also a minimal example of a project set up for loupe. The app itself has
no loupe code at all:

- `.loupe.json` is the config `loupe init` writes.
- `Loupe/Fixtures.swift` registers each screen with fixed sample data
  (`DemoData.swift`): SwiftUI views and a UIKit view controller. loupe compiles
  it into its own dylib; it is not part of the app target.
- The `#Preview` blocks in `Screens/` become fixtures too (`loupe list`).
- `RemoteConfig.swift` makes a network call at startup, which loupe blocks and
  reports under each render.

## Try it

```sh
cd Examples/LoupeDemo
loupe up                                  # build and start the hidden host
loupe render all --png /tmp/demo/         # every screen
loupe render Order --landscape            # the UIKit screen, phone landscape
loupe render Settings --device ipad --dark
loupe act Order tap "More"                # a real touch on a UIKit button
loupe down
```

No signing team or simulator is needed.
