# Source studies

Notes from reading the upstream tools loupe builds on. Each tool is a pinned, read-only git submodule under
`vendor/`; the studies give the commit they read, how the tool works step by step, its limits, its license, and
what loupe should take or change. They were written from source only; claims not confirmed in code are marked.

| Study | Covers | Licenses | Feeds into |
|---|---|---|---|
| [simless.md](simless.md) | [simless](https://github.com/abacusai/simless) (`vendor/simless`): iOS device build retagged to Mac Catalyst, injected runtime, in-process render server and a11y tree, shadow-module patch reload, `#Preview` fixtures, UI test emulation | Apache-2.0 (templates MIT-0) | render host and patch reload (layers 1–2); the engine is forked from it |
| [headless-render.md](headless-render.md) | [swiftui-render](https://github.com/olliewagner/swiftui-render) (`vendor/swiftui-render`): macabi compile, persistent daemon with `dlopen`; [SimRun](https://github.com/unixzii/SimRun) (`vendor/SimRun`): Simulator runtime on the Mac without a Simulator (SIP off) | MIT, MIT | why the default host is Catalyst-class; SimRun as a possible opt-in backend |
| [hot-reload.md](hot-reload.md) | [InjectionNext](https://github.com/johnno1962/InjectionNext), [HotReloading](https://github.com/johnno1962/HotReloading), [Inject](https://github.com/krzysztofzablocki/Inject) (`vendor/`), plus InjectionLite and DLKit: one-file recompile, `-interposable` + fishhook rebinding, vtable patching, protocol v4001 | MIT | live hot reload in the Simulator (layer 3, v0.2) |
| [sim-control.md](sim-control.md) | [baguette](https://github.com/tddworks/baguette), [serve-sim](https://github.com/EvanBacon/serve-sim), [agent-device](https://github.com/callstack/agent-device), [MobileBuildMCP](https://github.com/getsentry/MobileBuildMCP) (`vendor/`): Simulator input, screenshots, accessibility trees, element refs, settle detection, `xcodebuild` driving | Apache-2.0, Apache-2.0, MIT, MIT | Simulator verify (layer 4, v0.2) |
| [kiln.md](kiln.md) | [Kiln](https://github.com/haplollc/Kiln) (`vendor/Kiln`): on-device SwiftUI interpreter, its coverage and host-bridging gaps | MIT | sketch mode (layer 5, later) |

The synthesis, with the choices loupe makes and why, is [../architecture.md](../architecture.md).

To read a vendored tool's source: `git submodule update --init --depth 1 vendor/<name>`. Never edit files under
`vendor/`; changes to upstream code go into loupe's own sources with attribution.
