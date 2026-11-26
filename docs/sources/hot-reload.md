# Hot reload: InjectionNext, HotReloading, Inject

Sources studied:

| Repo | Path | Commit | Licence |
|---|---|---|---|
| johnno1962/InjectionNext | `vendor/InjectionNext` | `b39c9f1` (2026-09-28) | MIT |
| johnno1962/HotReloading | `vendor/HotReloading` | `f3a7854` (2026-05-25) | MIT |
| krzysztofzablocki/Inject | `vendor/Inject` | `67e3ee9` (2026-04-29) | MIT |
| johnno1962/InjectionLite (nested submodule of InjectionNext) | read from an upstream clone at the pinned SHA, outside `vendor/` | `20dd845` (2026-06-14) | MIT |
| johnno1962/DLKit (nested submodule of InjectionNext) | same method | `018d289` | MIT |

**Important:** InjectionNext's nested submodules (`InjectionLite`, `DLKit`, `SwiftTrace`, `fishhook`, `SwiftRegex5`) are **not checked out** under `vendor/InjectionNext/`. The in-app patch engine that InjectionNext ships (`Reloader`, `Sweeper`, generics and key-path hooks) lives in **InjectionLite/Sources/InjectionImpl**. `vendor/InjectionNext/Sources/InjectionNext/InjectionLite/*.swift` and `.../DLKit/*.swift` are symlinks into those empty submodule directories. I read InjectionLite and DLKit from clones at the exact SHAs pinned by InjectionNext's tree. I did not read SwiftTrace or fishhook. What I say about them comes from their call sites and is marked **[inferred]**.

Method: reading and grep only. Nothing was built or run.
Confidence markers: **[verified]** = traced in the code. **[inferred]** = follows from the code or from platform knowledge, not observed. **[unknown]** = the code doesn't settle it.

---

## Summary

- All three tools rely on one mechanism. You recompile **one** changed `.swift` file into an object file with the exact frontend command line the build used. You link that object into a throwaway `.dylib` with `-undefined dynamic_lookup`. The running app `dlopen()`s it. Every call site that points at an old function body is then repointed at the new one. That repointing works only because the app was linked with **`-Xlinker -interposable`**. The flag forces even intra-image calls to go through writable symbol pointers, which **fishhook** (`rebind_symbols_image`) overwrites. Non-final class methods are also patched in the class **vtable** inside Swift class metadata, and Objective-C methods are patched with `class_replaceMethod`.
- **InjectionNext** (current) splits the work. A Mac menu-bar app (`App/InjectionNext`) finds out when a file is saved and how to compile it, compiles it, links it and signs it. A thin in-app client, the SPM package (`Sources/`), connects back over TCP `127.0.0.1:8887`, receives "load this dylib" commands and runs InjectionLite's `Reloader` + `Sweeper`.
- The app gets compile commands three ways, in this order of precedence:
  1. **It launches Xcode as a child process with `SOURCEKIT_LOGGING=1`.** It then parses Xcode's stdout for SourceKit `key.compilerargs` (per open file) and for `editor-will-save-file` (the save event). This mode needs no file watcher.
  2. **"Proxy" mode.** It replaces the toolchain's `swift-frontend` with a shell script that forwards every `-c` invocation to the app on port 8896.
  3. **Fallback mode.** An FSEvents **file watcher** plus **`.xcactivitylog` grepping** (InjectionLite's `LogParser`). This is the mode for Cursor and VS Code, and since Xcode 16.3 it needs `EMIT_FRONTEND_COMMAND_LINES=YES`.
- **HotReloading** is the older InjectionIII engine packaged as SPM. It does the same thing with SwiftTrace's `dyld_interpose_tuple`/fishhook layer, a richer protocol (tracing, Xprobe, an experimental pseudo-dlopen on devices called "InjectionScratch"), and an in-simulator "standalone" mode that compiles from inside the app. Its own README says InjectionNext supersedes it.
- **Inject** does **no injection**. It is the UI-refresh glue:
  - `@ObserveInjection` (an `ObservableObject` bumped by the `INJECTION_BUNDLE_NOTIFICATION` notification).
  - `.enableInjection()` (wraps a view in `AnyView` and lazily loads a prebuilt injection bundle).
  - `ViewControllerHost`/`ViewHost`, which re-instantiate a UIKit/AppKit controller or view on each injection.
- UIKit refresh: after the patch, the `Sweeper` walks live objects by reflection, starting from `app.delegate` and `app.windows`, and calls `@objc func injected()` on instances of injected classes. It then posts `INJECTION_BUNDLE_NOTIFICATION`.
- What it **can** change: function, method, getter and setter bodies, including in structs and enums and including `final` methods; closures inside them; and C++. What it **can't** change: stored-property layout (the type's size changes, so injection is blocked once), the vtable shape of non-final classes (adding, removing or reordering methods), signatures, or default arguments without the "unhide" workaround. It also doesn't work with WMO builds or with `COMPILATION_CACHE_ENABLE_CACHING`.
- **Headless verdict for loupe:** yes. The minimum is:
  - a compile-command source (parse xcodebuild/activity logs, or capture them while loupe drives the build),
  - a one-file `swift-frontend` compile,
  - a `clang -dylib` link,
  - a small TCP server that speaks InjectionNext's protocol v4001.

  The **unmodified** InjectionNext SPM package then works as the in-app client. The protocol already includes `screenshot` → PNG, which is useful for agents. A file watcher is optional: an explicit `loupe reload <file>` is better for agents.
- **Catalyst render host:** mechanically yes. A Catalyst app is a macOS process and can `dlopen` an ad-hoc-signed dylib if it has no hardened runtime or has library validation disabled. Two things make it hard. First, the user's code has to compile for `*-apple-ios*-macabi` at all. Second, there are a few link and signing quirks (details below).

---

## Architecture per project and how the three relate

```
                    ┌──────────────── Mac side ────────────────┐        ┌──────────── app process (Simulator / device / Mac) ────────────┐
InjectionNext.app   │ MonitorXcode (Xcode stdout, SourceKit)   │        │ InjectionNext SPM package (DEBUG only)                          │
(App/InjectionNext) │ FrontendServer (:8896, swift-frontend.sh)│        │  ClientBoot.mm +load → connect 127.0.0.1:8887 (or multicast)    │
                    │ InjectionHybrid (FSEvents + log parsing) │  TCP   │  InjectionNext.swift  (SimpleSocket subclass, command loop)     │
                    │   → NextCompiler: compile/link/codesign  │◀──────▶│  InjectionLite/InjectionImpl (symlinked):                       │
                    │ InjectionServer (:8887 server)           │ 8887   │     Reloader  – dlopen, vtable patch, swizzle, fishhook rebind  │
                    │ ControlServer (/tmp/InjectionNext-       │        │     Sweeper   – injected() sweep + INJECTION_BUNDLE_NOTIFICATION│
                    │   control.sock, JSON, for its MCP server)│        │     Generics/KeyPaths – runtime hooks installed at +load        │
                    └──────────────────────────────────────────┘        │  DLKit (symbol tables, rebind) → fishhook                       │
                                                                        │  SwiftTrace (optional call tracing)                             │
                                                                        └─────────────────────────────────────────────────────────────────┘
Inject (SPM)  : app-side only. ObserveInjection/enableInjection/ViewControllerHost listen for
                Notification "INJECTION_BUNDLE_NOTIFICATION". Loads iOSInjection.bundle etc. from
                /Applications/InjectionIII.app or InjectionNext.app *only if* objc class "InjectionClient" is absent.
HotReloading  : older all-in-one: app-side InjectionClient/SwiftInjection/SwiftEval (+ optional in-sim standalone
                compile), Mac-side `injectiond` (InjectionIII server as SPM executable), ports 8898/8899.
```

### InjectionNext (`vendor/InjectionNext`)

Mac app, `App/InjectionNext/`:

| File | Role |
|---|---|
| `AppDelegate.swift` | Startup. `applyDeviceSettings` → `InjectionServer.startServer(openPort + ":8887")`, where `openPort` is `""` (loopback only) or `"*"` when "Enable Devices" is on. Also starts the UDP multicast responder for devices. |
| `InjectionServer.swift` | Per-client connection: `validateConnection`, `processResponses`, `sendCommand`, `requestScreenshot`. |
| `MonitorXcode.swift` | Launches `Xcode.app/Contents/MacOS/Xcode` through `Popen` with `SOURCEKIT_LOGGING=1` and `RUNNING_VIA_INJECTION_NEXT=1`. `processSourceKitOutput()` (line 97) is the save detector and the compile-args collector. |
| `NextCompiler.swift` | `inject(source:)` → `prepare` → `recompile` → `link` → `codesign` → send to the client. Holds the `[source: Compilation]` cache, gzipped JSON in `/tmp/injectionNext_<platform>_builds.json.gz`. |
| `FrontendServer.swift` | Proxy mode (TCP `:8896`, fed by `swift-frontend.sh` → `feedcommands`). Holds `CompilationArgParser`, which is shared with MonitorXcode. Also has the "Intercept Compiler" toolchain patch, `prepareSwiftUI` (a regex that adds `@ObserveInjection`/`.enableInjection()`) and `ensureInterposable` (patches `project.pbxproj`). |
| `InjectionHybrid.swift` | File-watcher mode (subclass of InjectionLite's `InjectionBase`). `HybridCompiler` delegates compile-command discovery to InjectionLite's `Recompiler`/`LogParser`. Detects a git `.lock` and pauses during branch switches. |
| `ControlServer.swift` | Opt-in (`defaults write com.johnholdsworth.InjectionNext mcpServer -bool true`). Unix socket `/tmp/InjectionNext-control.sock`, one JSON line per request (`status`, `watch_project`, `take_screenshot`, `get_last_error`, `get_logs`, …). Its Node MCP server lives in `mcp-server/`. |
| `ConfigStore.swift`, `Views/*` | SwiftUI settings. `sendEnvVars(to:)` pushes runtime options to the client. |

In-app package, `Sources/` (built only under `DEBUG`):

| File | Role |
|---|---|
| `InjectionNextC/ClientBoot.mm` | `+[NSObject(InjectionNext) load]` connects in the background. Skipped in Previews and XCTest (`InjectionBoot_inPreview`). |
| `InjectionNextC/SimpleSocket.mm` | Framing primitives, multicast discovery and the TCP server/client. |
| `InjectionNextC/include/InjectionClient.h` | Command and response enums, ports and the version. |
| `InjectionNext/InjectionNext.swift` | Handshake, platform report, `processCommandsFromApp()` (line 284), screenshot capture, env-var tracing options. |
| `InjectionNextC/InjectionTouchEvents.mm` | Touch capture and replay for the MCP server. |
| `InjectionNext/InjectionLite/*.swift` | Symlinks to InjectionLite `InjectionImpl`: `Reloader`, `Sweeper`, `Generics`, `KeyPaths`, `Common`, `Metadata`. **Not** `FileWatcher`/`Recompiler`/`LogParser`/`Unhider`, so the package has no standalone fallback unless InjectionLite is added separately. **[verified]** |
| `InjectionNextC/InjectionLite/InjectionBoot.mm` | +load: installs the generics hook, and the key-path hook if TCA is present or `INJECTION_KEYPATHS` is set. |

### InjectionLite (nested; the engine behind InjectionNext)

- `Sources/InjectionImpl` is the in-memory substrate described below.
- `Sources/InjectionLite` adds `InjectionLite` (standalone: an FSEvents watcher **inside the Simulator app**, calls `Recompiler` through `/bin/sh` `Popen`, then `Reloader`), `FileWatcher`, `LogParser` and `Recompiler`.
- `Sources/InjectionBazel` adds Bazel `aquery` support.

### HotReloading (`vendor/HotReloading`)

- App side (`Sources/HotReloading`):
  - `InjectionClient.swift`: the command loop, port `:8899`, SALT/KEY handshake.
  - `SwiftInjection.swift`: `inject(tmpfile:newClasses:)`, `patchSwiftVtable`, swizzle, sweep.
  - `SwiftInterpose.swift`: `interpose(functionsIn:)` builds `dyld_interpose_tuple`s and applies them with `SwiftTrace.apply(rebindings:)` (fishhook). `reverseInterposeStaticsAddressors` handles statics.
  - `SwiftEval.swift`: finds the compile command in logs, `link(dylib:…)`, `loadAndInject` (`fast_dlopen`/`dlopen` with `RTLD_NOW`).
  - `StandaloneInjection.swift`: in-simulator watcher and compile.
  - `DeviceInjection.swift`: the experimental "pseudo image" loader on devices via InjectionScratch, disabled by default (`simulateDlopenOnDevice = false` in `Package.swift`).
  - `Vaccine.swift`, `ReducerInjection.swift` (TCA), `DynamicCast.swift`.
- Mac side (`Sources/injectiond`): InjectionIII's server as an SPM executable (`start_daemon.sh`, now obsolete).

### Inject (`vendor/Inject`)

- `InjectConfiguration.swift`:
  - `loadInjectionImplementation`: returns early if `objc_getClass("InjectionClient")` exists. InjectionLite's `Common.swift` defines `@objc(InjectionClient)` on purpose, so that bundles aren't double-loaded. Otherwise it loads `iOSInjection.bundle`/`macOSInjection.bundle` from the app bundle, or from `/Applications/Injection{III,Next}.app/Contents/Resources/` (Simulator, macOS and Catalyst only).
  - `InjectionObserver`: `@Published injectionNumber`, incremented on `INJECTION_BUNDLE_NOTIFICATION`, optionally inside `withAnimation(InjectConfiguration.animation)`.
  - `InjectListener.onInjection`: for `NSObject` subclasses. Subscribes to `objectWillChange` and stores the subscription as an associated object.
- `Integrations/SwiftUI.swift`: `enableInjection()` = `AnyView(self)` (DEBUG only). `@ObserveInjection` = `@ObservedObject` on the shared observer.
- `Integrations/Hosts.swift`: `_InjectableViewControllerHost`/`_InjectableViewHost`. They hold a constructor closure, and on injection they tear down the child and **re-run the constructor**.
- `Integrations/KitFrameworks.swift`: makes `UIView`/`UIViewController` (and `NSView`/`NSViewController`/`NSWindow`) conform to `InjectListener`.

**How they relate.** InjectionNext (Mac app + client package) or HotReloading performs the injection. Inject (or johnno's HotSwiftUI) makes SwiftUI and UIKit *show* it. With the InjectionNext package linked, Inject loads no bundle and acts purely as the observer layer.

---

## Step-by-step injection pipeline (InjectionNext, Simulator)

### 0. App start (client)

1. `ClientBoot.mm` `+load` → `connectInBackground` → `connectToInjection:`. The host is `getenv("INJECTION_HOST")` or the `INJECTION_HOST` value in the bundle's Info.plist (`_insetting`), defaulting to `127.0.0.1`. On a **device** (not Simulator, not iOS-on-Mac) the client broadcasts a UDP packet to `x.x.x.255:8887` (`SimpleSocket getMulticastService`, packet `{int version=1, int hash(home-path), char host[256]}`) and connects to whichever Mac replies with the same hash. Address `"host:8887"`, one attempt. **[verified]**
2. On failure in the Simulator or on macOS, it starts `InjectionLite` standalone if that class is linked, unless `INJECTION_NOSTANDALONE` is set.
3. `InjectionBoot.mm` `+load` (separately) rebinds `swift_allocateGenericClassMetadata` → `injection_allocateGenericClassMetadata`, which records every generic specialisation by base name. It also rebinds `swift_getKeyPath` if TCA (`_$s22ComposableArchitecture6LoggerCN`) is present or `INJECTION_KEYPATHS` is set. Both use fishhook through `DLKit.appImages.rebind`. **[verified]**

### 1. Handshake (`InjectionNext.runInBackground`, `InjectionServer.validateConnection`/`processResponses`)

- Client → `int 4001`, then `string key`. The key is `NSHomeDirectory()` in the Simulator and on macOS. On devices and Catalyst it is `INJECTION_KEY`: the compile-time `__FILE__` path of `SimpleSocket.mm` for SPM, or `UserHome` from the Info.plist for prebuilt bundles. The server accepts the client only if `key.hasPrefix(serverHome)`.
- Client → `platform(0) "iPhoneSimulator" "arm64"`, `projectRoot(5)` if `INJECTION_PROJECT_ROOT` is set, `tmpPath(3) NSTemporaryDirectory()`, optionally `detail(6)`/`bazelTarget(7)`, then `executable(8) Bundle.main.executablePath`.
- Server → `xcodePath(3)`. When it receives `tmpPath` it registers the client and sends the `setenv(6)` batch (`ConfigStore.sendEnvVars`). If MCP is on, it also sends `captureEvents(10)`. If `tmpPath` contains `/Xcode/UserData/Previews/`, the server drops the connection.

### 2. Save detection (Mac)

- **Xcode mode (`MonitorXcode.processSourceKitOutput`).** Lines in Xcode's stdout:
  - `  key.request: source.request.editor.open,` / `.diagnostics,` / `.activeregions,` / `.relatedidents,` followed by `  key.compilerargs: [` and then one quoted argument per line. These arguments are accumulated with `CompilationArgParser` and stored per source (`NextCompiler.store`). Index-build `Index.noindex/Build/` paths are mapped back to `Build/`. `-fsyntax-only`/`-o <x>` are dropped, and `-working-directory` is captured.
  - `  key.request: source.request.indexer.editor-will-save-file,` → the next quoted string is the saved path → `recompiler.inject(source:)` on the serial `compileQueue`.
  - Consequence: a file can be injected only after it has been **opened in Xcode in this session**, or after its args were cached on disk. Otherwise you get "Postponing … Have you viewed it in Xcode?" and the injection runs once the args arrive.
- **Proxy mode (`FrontendServer`).** `swift-frontend.sh` runs the real `swift-frontend.save "$@"`. On `-c` it backgrounds `feedcommands "2.0" "$(env)" frontend.save args…`, which writes `int COMMANDS_VERSION, string HOME, cstr…` to `127.0.0.1:8896`. `processFrontendCommandFrom` stores one compilation per `-primary-file`. It **modifies `Xcode.app`'s toolchain**: it moves `swift-frontend` to `.save` and symlinks `swift`, `swiftc` and friends.
- **Watcher mode (`InjectionHybrid` / InjectionLite `FileWatcher`).**
  - FSEvents on the project root plus `~/Library/Developer`. The default pattern is `[^~]\.(mm?|cpp|cc|swift|lock|o)$`. Paths under `DerivedData/` and macro expansions are ignored.
  - A 1 s debounce per file.
  - The watcher is backdated by 10k events at start to discover the newest `Logs/Build/*.xcactivitylog` (`FileWatcher.derivedLog`). `.o` writes are used to learn `objectsBase`.

### 3. Recover the compile command

- **Xcode or proxy:** this is already a stored `Compilation{arguments, swiftFiles, workingDir, env}`.
- **Log parsing (InjectionLite `LogParser.command`):**

  ```
  cd <Logs/Build> && for log in `ls -t *.xcactivitylog`; do
    gunzip <$log | tr '\r' '\n' | grep -v builtin-ScanDependencies | grep -v llvmcas:// |
    grep " -primary-file <escaped source> " [| grep SDKs/<platform>] && echo $log && exit; done
  ```

  - Fallback for Xcode 26.3 without `EMIT_FRONTEND_COMMAND_LINES`: grep `builtin-Swift-Compilation -- … -module-name <App>`. This then reuses the **existing** `.o` from `objectBases` instead of recompiling, so it works only for the main module.
  - `makeSinglePrimary()` strips every `-o`, removes per-file options (`Reloader.optionsToRemove`: `-pch-output-dir`, `-supplementary-output-file-map`, `-emit-(reference-)dependencies`, `-emit-const-values`, `-serialize-diagnostics`, `-index-store-path`, `-index-unit-output-path`, `-clang-build-session-file`, `-Xcc -ivfsstatcache -Xcc`), keeps only the injected `-primary-file`, and fixes path casing in the Simulator.
  - If the `-filelist` temp file is gone, `recoverFileList` rebuilds it from the `-output-file-map` JSON.
  - Commands are cached in `/tmp/InjectionLite_<app>_<sdk>_builds.plist`. A command containing `llvmcas://` is rejected because the compilation cache is incompatible.

### 4. Compile one file (`NextCompiler.recompile`, line 267)

```
<toolchain>/usr/bin/swift-frontend  <stored args minus -o, -whole-module-optimization,
      -internalize-at-link, -no-serialize-debugging-options; minus -validate-clang-modules-once,
      -frontend-parseable-output, optionsToRemove>
  -c -filelist /tmp/injectionNext.filelist -primary-file <source>
  -warn-long-expression-type-checking=150
  -external-plugin-path <Platform>/Developer/usr/lib/swift/host/plugins#<…>/bin/swift-plugin-server
  -external-plugin-path <Platform>/Developer/usr/local/lib/swift/host/plugins#<…>/bin/swift-plugin-server
  -plugin-path <toolchain>/usr/lib/swift/host/plugins -plugin-path <toolchain>/usr/local/lib/swift/host/plugins
  -o /tmp/injectionNext_<n>.o -DDEBUG -DINJECTING
```

- For ObjC and C sources it uses `clang -c <src> -Xclang -fno-validate-pch` instead.
- It runs in the stored working dir with the stored env (proxy mode).
- Any ` error: ` in the output fails the compile and saves `lastError`.
- Three consecutive failures evict the cached command.
- `Reloader.extractLinkCommand(from:)` parses `-sdk`/`-isysroot` → `sysroot`, `xcodeDev`, `platform`.

### 5. Link (`NextCompiler.link` + `Reloader.extractLinkCommand`, InjectionLite `Common.swift:128`)

```
"<toolchain>/usr/bin/clang" -arch "<arm64|x86_64>" -Xlinker -dylib -isysroot "<sysroot>" <osSpecific>
  -L"<toolchain>/usr/lib/swift/<platform lowercased>"
  -undefined dynamic_lookup -dead_strip -Xlinker -objc_abi_version -Xlinker 2
  -Xlinker -interposable -fobjc-arc -fprofile-instr-generate
  -L "<frameworks>" -F "<frameworks>" -rpath "<frameworks>" -rpath /usr/lib/swift
  -rpath "<toolchain>/usr/lib/swift-5.5/<platform>"
  /tmp/injectionNext_<n>.o -o "<client tmpPath>/eval_injection_<Source>_<n>.dylib"
```

- `osSpecific` is `-mios-simulator-version-min=9.0`, `-miphoneos-version-min=9.0`, the tvOS equivalents, or `-mmacosx-version-min=10.11 -target …` (the `-target` is copied from the compile command). For `XR*` it is empty and a warning is logged.
- `<frameworks>` = `Bundle.main.privateFrameworksPath`. **Inside the Mac app this is InjectionNext.app's own Frameworks dir**, so that `-L/-F/-rpath` does nothing useful there. **[verified, harmless]**
- `-undefined dynamic_lookup` is what makes this work. The dylib's references to everything else in the app (other types, functions, metadata) are left unresolved and bound by dyld at `dlopen` against already-loaded images.
- Hidden symbols are a problem: Swift **default-argument generators** are emitted *private extern*, so loading fails with "symbol not found in flat namespace '…A_'" (see Unhider below).
- When device testing is on, the link adds `-F /tmp/InjectionNext.Products -F <platform>/Library/Frameworks -L <platform>/usr/lib -framework XCTest -lXCTestSwiftSupport`.

### 6. Sign (`NextCompiler.codesign`, line 392)

| Platform | Signing |
|---|---|
| `iPhoneSimulator` | Not signed by InjectionNext. On Apple Silicon `ld` applies an ad-hoc linker signature by itself **[inferred]**. |
| Platform ending in `Simulator`, or `MacOSX` | `codesign --force -s - <dylib>` (ad-hoc), with `CODESIGN_ALLOCATE` set. |
| Anything else (`iPhoneOS`, … **and Catalyst, which reports `"MacOS"`**) | Uses `ConfigStore.codesigningIdentity`, written by `copy_bundle.sh` (`defaults write com.johnholdsworth.InjectionNext codesigningIdentity "$EXPANDED_CODE_SIGN_IDENTITY"`) or picked in the UI. **[verified]** |

### 7. Deliver (`NextCompiler.inject`, line 124)

- `useFilesystem = client.isLocalClient`: the peer is `127.0.0.1` or one of the Mac's own interface addresses (`SimpleSocket runServer`).
  - **Simulator/Mac (local):** the dylib was linked straight into the client's `tmpPath`, which is a real host path for the Simulator. The server sends `load(1) "<path>"`.
  - **Device (remote):** the server sends `inject(2) "/eval_injection_X_n.dylib"` followed by `data <bytes>`. The client writes them to `NSTemporaryDirectory()+name` and loads that file.
- `unsupported()` compares the dylib's exported `$s` symbol list (minus closures `fU`, `MD`, `Oh`, `Wl`, `WL`) with the previous injection of the same file. If the count differs it logs "Symbols altered, this may not be supported".

### 8. Load and patch (client: `processCommandsFromApp` → `injectAndSweep` → InjectionLite `Reloader.loadAndPatch`, line 178)

All of this runs on `Reloader.injectionQueue`, which is **the main queue on iOS** and a private queue on macOS.

1. `dyload` (line 75):
   1. Before loading, it records the type size of every `…N` (type metadata) symbol in the new file using `dlsym(RTLD_DEFAULT)` + the value witness table (`size`), or `ClassSize` for classes. With `INJECTION_PRESERVE_STATICS` it also records the current `…vau` (mutable addressor) values.
   2. `DLKit.load` → **`dlopen(dylib, DLKit.dlOpenMode)`**. The default is `RTLD_NOW`; the app sends `INJECTION_DLOPEN_MODE`, which defaults to `RTLD_NOW|RTLD_GLOBAL`.
   3. It compares sizes. On a change it logs "Size of type 'X' changed" and **refuses the first attempt**. Retrying the same injection forces it through.
   4. It translates load errors into hints: default arguments → run "unhide"; "different Team IDs" → disable library validation; "code signature invalid" → wrong identity.
2. `patchClasses` (line 214):
   1. For each `…CN` (Swift class metadata) and `OBJC_CLASS_$_…` symbol in the new image, it finds older **versions of the same class** by scanning `objc_copyClassList` for an equal `_typeName`.
   2. `patchSwift` → `iterateSlots`: it treats the class as `TargetClassMetadata`. The vtable starts at `&IVarDestroyer`. The slot count is `(ClassSize - ClassAddressPoint - sizeof(TargetClassMetadata)) / sizeof(ptr)`. For every slot whose new implementation is an injectable symbol, it overwrites the old slot. If an earlier injection already replaced a superclass method, it uses that one (`Reloader.interposed[sym]`). A `ClassSize` mismatch → "Adding or [re]moving methods of non-final classes is not supported… make the class final".
   3. Objective-C: `swizzle(oldClass:from:)` = `class_copyMethodList(new)` + `class_replaceMethod(old, sel, imp, types)`, run for the class and for its metaclass (`object_getClass`).
   4. Classes inheriting from a generic, where the ObjC runtime APIs crash, get only `swizzleBasics`: `injected` and `viewDidLoad`.
   5. Injected **generic** classes (from `…CMa` accessors) are patched later, per specialisation recorded by the alloc hook (`Sweeper.hookedPatch` → `newPatchSwift`, which looks up each existing slot's symbol by name in the new image).
3. `interposeSymbols` (line 445):
   1. For **every** symbol in the new image that has a value and passes `injectableSymbol`, it collects `(name, newImpl)` and remembers it in `Reloader.interposed`.
   2. `DLKit.appImages.rebind(names:values:)`: for each loaded image whose path is in the main bundle, in a `/DerivedData/…framework/`, an `.xctest/`, or contains `/eval` (earlier injections), it calls **`rebind_symbols_image(header, slide, rebindings, n)`** (fishhook). A rebinding counts as successful when fishhook writes the previous value to the `replaced` slot.
   3. It then rebinds the **new** image with all earlier interposes plus the preserved statics, so that code in the new dylib calls the newest version of functions injected earlier and does not re-initialise statics.
   4. If nothing was patched: "No symbols replaced, have you added -Xlinker -interposable…".
4. `injectableSymbol` (line 527), quoted rule:
   - Any C++ `_ZN…`.
   - Swift `$s…` not followed by `S`/`s` (stdlib), and ending in one of:
     - `C`
     - `fD` (deallocating deinit)
     - `F`/`ZF` (function or static function, but not `MF`)
     - `g`/`s` (getter/setter, including `Z`)
     - `Tu` (async function pointer)
     - `vau` (mutable addressor, excluded when preserving statics)
     - `vM` (modify coroutine)
5. `Sweeper.sweepAndRunTests` (`DispatchQueue.main.async`):
   1. Patch the generic specialisations.
   2. Call class-level `+injected` on every patched old class.
   3. If any class implements instance `injected`, run **`SwiftSweeper`**. It is seeded with `[UIApplication.shared.delegate] + UIApplication.shared.windows` (`NSApplication` on macOS). It recurses with `Mirror` through structs, enums, optionals, collections and dictionaries, and with `class_copyIvarList` for ObjC object ivars (skipping `_*`, `WK*` and `NS*` classes except `NSWindow`). It calls `injected()` on each instance whose class is an injected class or its `NSKVONotifying_` subclass. `INJECTION_SWEEP_EXCLUDE` (regex) skips types, and `INJECTION_SWEEP_DETAIL` logs them.
   4. `NotificationCenter.default.post(name: "INJECTION_BUNDLE_NOTIFICATION", object: newClasses)`. This is posted on the main thread.
   5. If the injected classes include an `XCTestCase` subclass, `+[NSObject runXCTestCase:]` runs that suite in-app.
6. The client replies `injected(1)`, or `unhide(4)` followed by `failed(2)`. The Mac app only changes its menu-bar icon colour.

### 9. Redraw

- **SwiftUI:** the `body` getter (`…4bodyQrvg`, which ends in `g`) has been interposed, but SwiftUI calls it again only when a dependency changes. `@ObserveInjection var inject` makes the view depend on `InjectionObserver.injectionNumber`, which the notification bumps, so `body` is re-evaluated and calls the new code. `.enableInjection()` returns `AnyView(self)`. Without that type erasure, an edit that changes the opaque `some View` type would hand SwiftUI a value of a different concrete type than the one its existing graph and callers were specialised for **[inferred from the comment "in case the underlying view structure changes"]**.
  - InjectionNext's "Prepare SwiftUI" (`AppDelegate.prepareSwiftUI`) regex-inserts both into each `var body: some View`. It also appends a fallback `InjectionObserver`/`ObserveInjection` shim to the `@main` file if neither Inject nor HotSwiftUI is imported.
- **UIKit:**
  - Implement `@objc func injected()` on the VC or view (typically calling `viewDidLoad()` or a `configure()`), or observe the notification. The sweep finds only objects **reachable from the app delegate or the windows** via stored properties and ivars.
  - HotReloading adds `UIViewController.injectVC()`, which removes subviews and sublayers and calls `viewDidLoad()`, and an optional "Vaccine" (snapshot cross-fade + reload).
  - Inject's `ViewControllerHost(MyVC())` replaces the instance entirely through its stored autoclosure on `objectWillChange`. It copies the title, nav items, tab item and so on.

### Standalone variant (InjectionLite / HotReloading in the Simulator)

Steps 2–5 run **inside the Simulator app process**. FSEvents is reached via `dlsym(RTLD_DEFAULT, "FSEventStreamCreate")` "Yes, this api is available inside the simulator". The compile, link and `ls`/`gunzip` steps are `Popen` shell commands spawned from the simulated app. This works because a Simulator app is a host macOS process with host filesystem access. It also works for unsandboxed macOS apps. It cannot work on a device (`InjectionBase.performInjection` logs that it "can only be used in the simulator or unsandboxed macOS"). **[verified]**

---

## Key techniques (exact flags and runtime calls)

| Technique | Where | Detail |
|---|---|---|
| Make call sites patchable | the app's Debug `OTHER_LDFLAGS` | `-Xlinker -interposable` (two separate entries). For local packages: `linkerSettings: [.unsafeFlags(["-Xlinker","-interposable"], .when(configuration: .debug))]`. The README notes that `.when(configuration:)` is ignored for local packages and offers a workaround gated on `RUNNING_VIA_INJECTION_NEXT`. Effect: ld routes calls to exported symbols, even within an image, through indirect symbol pointers that fishhook can rewrite **[inferred from INTRO.md and ld semantics]**. |
| Patch dylib link | `Common.swift:182`, `SwiftEval.swift:603` | `-Xlinker -dylib -undefined dynamic_lookup -dead_strip -Xlinker -interposable -fobjc-arc -fprofile-instr-generate` (the last one satisfies `__llvm_profile_runtime` when the app has coverage on). |
| One-file compile | `NextCompiler.recompile` | `swift-frontend -c -filelist <all module files> -primary-file <file> -o x.o -DDEBUG -DINJECTING` + macro plugin paths. Non-primary files are parsed but not emitted, so cross-file types resolve. |
| Load | DLKit `load(dylib:)` | `dlopen(path, RTLD_NOW[|RTLD_GLOBAL])`. HotReloading: `fast_dlopen`/`dlopen(RTLD_NOW)`. |
| Rebind functions | DLKit `Interposing.swift:73`; HotReloading `SwiftInterpose.swift` | fishhook `rebind_symbols_image(header, slide, rebindings, count)` over `_dyld_image_count()` images, filtered to app images. HotReloading builds `dyld_interpose_tuple{replacement, replacee}` and converts it to fishhook rebindings (the original `dyld_dynamic_interpose` path is kept behind `ORIGINAL_2_2_0_CODE`). |
| Symbol discovery | DLKit `ImageSymbols`/`FileSymbols` | Walks LC_SYMTAB and the export trie of the new image. `dladdr`-style reverse lookup via `trie_dladdr`. Demangling via `swift_demangle`. **[inferred from names; the C side was not read]** |
| Vtable patch | `Reloader.iterateSlots`/`patchSwift` | Direct writes into `TargetClassMetadata` slots after `IVarDestroyer`. A Swift class is detected with `Data & 0x1` (old) or `Data & 0x3` (new). |
| ObjC methods | `Reloader.swizzle` | `class_copyMethodList`, `class_getInstanceMethod`, `class_replaceMethod`, applied to the class and its metaclass. Categories are counted via `_OBJC_$_CATEGORY_`. |
| Old class versions | `Reloader.versions(of:)` | `objc_copyClassList` + `_typeName` equality. The ObjC runtime prints "duplicate class" warnings, which are expected. |
| Generic classes | `Generics.swift` | Fishhook `swift_allocateGenericClassMetadata` → registry `[baseName: [metadata]]`. At injection time, each specialisation's vtable is patched by symbol-name lookup. |
| Key paths (TCA) | `KeyPaths.swift` | Hook `swift_getKeyPath`. Uses `Thread.callStackReturnAddresses` to find the calling `body.getter`, then caches key paths per call site and ordinal so identity survives injection. A new key-path expression → warning: restart. |
| Statics | `Reloader.dyload`/`interposeSymbols` (`INJECTION_PRESERVE_STATICS`) | Rebinds the new image's `…vau` addressors back to the originals so top-level and static vars keep their values. HotReloading also always reverse-interposes witness-table accessors (`Wl`). |
| Type-size guard | `Reloader.sizeof` | Value witness table `size` (`metadata[-1]`), or `ClassSize` for classes. |
| Default-arg "unhide" | InjectionLite `Unhider.swift` | Rewrites every `.o` under `DerivedData/…/Build/Intermediates.noindex`: symbols matching `^\$s.*(A\d*_|M[cgn])$` with `N_PEXT` get `n_type = 0xf`, `n_desc = N_GSYM`. The objects are then saved and the **app must be relinked and restarted**. This is not in the InjectionNext package; the Mac app has it (`Unhider.startUnhide`). |
| SourceKit tap | `MonitorXcode` | `SOURCEKIT_LOGGING=1` on a child Xcode process, then parse stdout. |
| Compiler tap | `FrontendServer` | Replace `swift-frontend` in `XcodeDefault.xctoolchain/usr/bin` with `swift-frontend.sh`. |
| Device discovery | `SimpleSocket multicastServe/getMulticastService` | UDP broadcast on every non-10.x, non-127.x interface to port 8887. The hash is computed from the user's home path (`/Users/<name>`), extracted from `__FILE__`. |

---

## Protocol between host and app (InjectionNext v4001)

**Transport.**
- TCP. The server listens on `127.0.0.1:8887`, or `*:8887` with devices enabled.
- `SimpleSocket` sets `SO_NOSIGPIPE`, `TCP_NODELAY`, `SO_REUSEADDR` and `FD_CLOEXEC`.
- One client is "current" (`InjectionServer.currentClient` = last connected).

**Framing** (`SimpleSocket.mm`), all native byte order (little-endian on every Apple CPU):

| Type | Encoding |
|---|---|
| `int` | `int32` |
| `string` | `int32 byteLength` + UTF-8 bytes (no terminator) |
| `data` | `int32 length` + bytes |
| `file` (`sendFile`) | `int32 size` + chunks of at most 16384 bytes, or `INT_MAX` + error string |

`readInt` returns `~0` (EOF) on a short read. Each message is `int command` followed by its arguments. There are no request IDs and no length prefix on the message itself.

Client → server, `InjectionResponse`:

| # | Name | Args |
|---|---|---|
| — | handshake | `int 4001`, `string key` (see step 1) |
| 0 | `platform` | `string platform` (`iPhoneSimulator`, `iPhoneOS`, `MacOSX`, `MacOS` = Catalyst, `AppleTV*`, `XR*`), `string arch` |
| 1 | `injected` | — |
| 2 | `failed` | — (no error text; the error goes to the app's stdout) |
| 3 | `tmpPath` | `string` |
| 4 | `unhide` | — (load failed, probably default arguments) |
| 5 | `projectRoot` | `string` (makes the server start a file watcher on it) |
| 6 | `detail` | `string` |
| 7 | `bazelTarget` | `string` |
| 8 | `executable` | `string` |
| 9 | `screenshotData` | `string mime` (`image/png` or `""`), `data png` |
| 10 | `touchEvent` | `string json` |
| 11 | `replayComplete` | `string json` |
| ~0 | `exit` | — |

Server → client, `InjectionCommand`:

| # | Name | Args | Client action |
|---|---|---|---|
| 0 | `log` | `string` | `print` to the app console |
| 1 | `load` | `string path` | `injectAndSweep(path)` |
| 2 | `inject` | `string name`, `data dylib` | write to `NSTemporaryDirectory()+name`, then `injectAndSweep` |
| 3 | `xcodePath` | `string` | sets `Reloader.xcodeDev` (used to load XCTest) |
| 4 | `sendFile` | `string path` (ends in `/` → `mkdir`), then a `file` | `recvFile` |
| 5 | `metrics` | `string json` | posts a notification named `json.notification_name` |
| 6 | `setenv` | `string name`, `string value` (`"__NULL__"` = unset), repeated as `6 name value`, ended by `int 7` (`endenv`) | `setenv` + tracing switches |
| 8 | `screenshot` | — | `window.drawHierarchy(afterScreenUpdates: true)` on the key window → PNG |
| 9 | `replayEvents` | `string json` | `InjectionReplayTouchEventsJSON` |
| 10 | `captureEvents` | — | installs the touch capture |
| 1000 | `invalid` | — | handshake rejected |
| ~0 | `EOF` | — | — |

Other channels in InjectionNext:
- `:8896` for compile commands. `COMMANDS_VERSION` is a salt generated at app build time (`/tmp/InjectionNextSalt.h`).
- `/tmp/InjectionNext-control.sock` for JSON control. TCP `:8919` only answers "upgrade".
- HotReloading uses a **different, incompatible** protocol: port 8899 (8898 for InjectionIII), a `INJECTION_SALT` + `INJECTION_KEY` handshake, and 38 commands including the Mac-side `sign`/`signed` round-trip.

---

## Setup an app needs (minimal)

1. **Debug linker flag** on every target whose code should be injectable (app, frameworks, local packages): `-Xlinker -interposable`. Without it only non-final class methods and ObjC methods inject, via the vtable and swizzling.
2. **Add the InjectionNext package** (product `InjectionNext`). All of its code is behind `#if DEBUG`. For SPM, "DEBUG" requires a configuration whose name contains "Debug" (HotReloading README). Alternatives:
   - copy a prebuilt `iOSInjection.bundle` with `copy_bundle.sh` (needs `ENABLE_USER_SCRIPT_SANDBOXING=NO`), then load it with `Bundle(path:).load()` or through Inject;
   - add the linker flag `…/lib$(PLATFORM_NAME)Injection.dylib`.
3. **Build settings:**
   - per-file compilation (no WMO in Debug);
   - `COMPILATION_CACHE_ENABLE_CACHING` off;
   - for log-parsing or watcher mode on Xcode 16.3+, the user-defined setting `EMIT_FRONTEND_COMMAND_LINES=YES`.
4. **SwiftUI:** `import Inject` (or HotSwiftUI), `@ObserveInjection var inject` in each view, and `.enableInjection()` as the last modifier of `body`.
5. **UIKit:** `@objc func injected()` on view controllers, or `ViewControllerHost(...)`.
6. **Scheme env, optional:**
   - `INJECTION_PROJECT_ROOT=$(SRCROOT)` (auto file-watch);
   - `INJECTION_HOST=<mac ip>` (device without broadcast);
   - `INJECTION_NOSTANDALONE`, `INJECTION_PRESERVE_STATICS`, `INJECTION_DETAIL`, `INJECTION_SWEEP_EXCLUDE`, `INJECTION_TRACE*`.
7. **macOS apps:** with the hardened runtime on, add the "Disable Library Validation" entitlement during development (`Reloader.dyload` hint).
8. **Devices:** turn on "Enable Devices", which opens `*:8887` and the UDP responder. Pick the signing identity. Accept iOS's local-network prompt (the client hints at it on `EHOSTUNREACH`). For tests on a device, add the `copy_bundle.sh` build phase. Whether the iOS multicast entitlement is required for the broadcast is **[unknown]**; `INJECTION_HOST` avoids the broadcast entirely.

---

## Limitations and failure modes (from the code)

| Area | Behaviour |
|---|---|
| Stored properties, enum layout | The type size changes → the first attempt is blocked ("Size of type … changed … this injection is blocked"), and a forced retry "will likely fail". Live instances keep the old layout. |
| Non-final class methods added, removed or reordered | `ClassSize` mismatch → warning, "Your application will likely crash". Making the class `final` avoids it, because then calls are interposed rather than dispatched through the vtable. |
| Signatures, new symbols | The new symbol set differs → "Symbols altered, this may not be supported". Existing callers still use the old mangled names. A new function is reachable only from code in the injected file. |
| New types | New types in the injected file load (as a new image). With no "old version", nothing gets patched, so existing code can't see them unless the injected file's code uses them. ObjC prints duplicate-class warnings. |
| Default arguments | `symbol not found in flat namespace '…A_'` → `unhide` response → the user must run "Unhide Symbols", then relink and restart. |
| Too-restrictive access | Hidden or private symbols referenced across files fail to bind at `dlopen` (HotReloading hint text). |
| Inlining | Code inlined into other files' callers doesn't change. **[inferred]** Debug `-Onone` keeps this rare; `@inlinable` and `@_transparent` defeat it. |
| Getters returning generics | Skipped on purpose (`patchSwift` `continue` for `.getter :` ending in `>`; HotReloading `traceAndReplace`). |
| Classes inheriting from generics | Only `injected()`/`viewDidLoad` get swizzled; the ObjC runtime APIs crash on them. |
| Generic class specialisations | Patched only if they were allocated after the +load hook ran (registry). |
| Statics | Re-initialised on every injection unless `INJECTION_PRESERVE_STATICS` is set. |
| Key paths | A new key-path expression in a `body` → "restart your application". |
| Build modes | WMO is incompatible. Compilation caching (`llvmcas://`) is incompatible. Xcode 16.3+ logs lack frontend lines without `EMIT_FRONTEND_COMMAND_LINES`, and the Xcode 26.3 `builtin-Swift-Compilation` fallback works only for the main module's existing `.o`. |
| Xcode mode | Xcode must be launched **by the app** (stdout capture). `MonitorXcode.init` refuses if any Xcode is already running. Files must have been opened in Xcode (SourceKit args) or cached. A running Xcode not launched by the app means "Injection will not be possible". |
| Proxy mode | Rewrites the toolchain inside `Xcode.app`. Needs a writable toolchain dir, and the app must be in `/Applications` (the script path is hard-coded). |
| Git operations | A `.git/*.lock` seen together with source changes → all processing stops until the app relaunches. |
| Previews, tests | The client is inert under `XCODE_RUNNING_FOR_PREVIEWS`, `XCTestBundlePath`, `XCTestSessionIdentifier` and `XCTestConfigurationFilePath` (HotReloading allows tests with `INJECTION_USEINTESTS`). |
| Xcode version mix | `ClassAddressPoint` mismatch → "Mixing Xcode versions… Clean Build Folder". |
| Coverage | `___llvm_profile_runtime` load failure → turn off coverage (HotReloading hint). InjectionNext links `-fprofile-instr-generate` to avoid it. |
| Sweep | Finds only objects reachable from the delegate and windows through stored properties and ivars. Can crash on exotic types (hence `INJECTION_SWEEP_EXCLUDE`). The notification is the documented fallback. |
| Devices | dlopen of a dylib signed by the developer identity. Requires the same team and a development-signed app (`get-task-allow`) **[inferred]**. "Sometimes a device will not connect first time after unlocking" (README). Device XCTest requires `copy_bundle.sh`; otherwise dlopen fails on `@rpath/XCTest.framework`. HotReloading's no-dlopen "InjectionScratch" path is experimental and off. |
| Catalyst | It reports platform `MacOS`, so `NextCompiler.codesign` takes the *device* path and uses the configured identity, not ad-hoc. **[verified; likely unintended]** |
| GUI coupling (InjectionNext.app) | `InjectionServer.error` → `NSAlert.runModal()` on main. `NSOpenPanel` prompts for the watch directory in proxy mode. `ensureInterposable` offers to edit `project.pbxproj`. None of this suits headless use. |
| Concurrency | One compile at a time (`NextCompiler.compileQueue` serial). The `pendingFilesChanged` lock is a `DispatchQueue.main.sync` hop (TODO.md lists a possible deadlock). |
| Failure reporting | `failed(2)` carries no reason. Compiler errors live only in the Mac app (`NextCompiler.lastError`, ControlServer `get_last_error`). Load errors live only in the app's stdout. |

---

## License notes

- InjectionNext (2024), InjectionNext/App (2024), HotReloading (2021; `Contents/Resources/LICENSE` 2017), InjectionLite (2023), DLKit (2021): **MIT, © John Holdsworth**.
- Inject: **MIT, © 2021 Krzysztof Zabłocki**.
- Bundled third-party code reached through these packages:
  - **fishhook**: Facebook, **BSD-3-Clause** **[inferred; header present in `HotReloading/Contents/Resources/fishhook.h`, licence text not re-read]**. Keep its notice.
  - SwiftTrace (MIT, johnno1962) includes `imp_implementationForwardingToSelector` (MIT, per the HotReloading README).
  - The prebuilt InjectionNext bundles embed **Nimble and Quick (Apache-2.0)** (README).
  - HotReloading's Xprobe UI embeds canviz and CodeMirror (MIT, per the README).
- Every licence here is permissive, so loupe can vendor, fork or port any of it with attribution. Avoid shipping the prebuilt binary bundles. Build from source so the dependency set is known.

---

## What loupe should take / change

### Take as-is

1. **The in-app patch engine** (InjectionLite `InjectionImpl` + DLKit + fishhook). It is mature and handles the hard cases: vtables, generics, key paths, statics, the size guard. Use it through the **published InjectionNext SPM package unchanged**, so loupe carries no client fork in phase 1. Recommendation: add `InjectionLite` and `DLKit` as their own `vendor/` submodules, or run `git submodule update --init --recursive` inside `vendor/InjectionNext`, so the engine source is actually present for review.
2. **The compile recipe:** one-file `swift-frontend -c -filelist -primary-file`, stripping the same `optionsToRemove`, WMO and `-o` flags, plus the macro `-external-plugin-path`s.
3. **The link recipe:** `clang -dylib -undefined dynamic_lookup -Xlinker -interposable -fprofile-instr-generate`, with the `osSpecific`/`-target` handling.
4. **The UI-refresh contract:** the `INJECTION_BUNDLE_NOTIFICATION` name, Inject's `@ObserveInjection`/`.enableInjection()` and `ViewControllerHost`. These are the de-facto standard that existing apps already adopt, so loupe should not invent new names. Loupe's "prepare" step can reuse the regex from `prepareSwiftUI` (or Inject's README build-phase script), but loupe should **propose the edits as a patch** rather than silently rewriting files.

### Headless CLI without InjectionNext.app: the minimum

Yes, it is feasible, and the protocol is small. The minimum is:

| Piece | Minimal implementation | Notes |
|---|---|---|
| **Socket server** | Listen on `127.0.0.1:8887`. Accept, read `int 4001` + `string key` (check the `$HOME` prefix), send `xcodePath(3)`, read `platform`/`tmpPath`/`executable`. Optionally send `setenv` + `endenv(7)` (e.g. `INJECTION_DETAIL=1`). | About 150 lines in any language. Little-endian int32 + length-prefixed strings. Must refuse to start, or warn, if InjectionNext.app already owns 8887. |
| **Compile-command source** | Because loupe already drives `xcodebuild`, pass `EMIT_FRONTEND_COMMAND_LINES=YES` and `COMPILATION_CACHE_ENABLE_CACHING=NO`, and **capture the per-file frontend lines from the build** (xcodebuild stdout, or `Logs/Build/*.xcactivitylog` with `gunzip | tr '\r' '\n' | grep -- "-primary-file <src> "`). Build a `[source: args]` map once per build, like `NextCompiler.Compilation`. | Whether xcodebuild's stdout prints the frontend lines with that setting, or only the activity log has them, is **[unknown]**; check the activity log first because InjectionLite proves it works. Avoid proxy mode (it edits `Xcode.app`, which is not acceptable on a shared machine) and SourceKit tapping (needs the Xcode GUI). |
| **Change trigger** | Primary: an explicit `loupe reload <file…>` command from the agent, which is deterministic and returns a result. Optional: an FSEvents watcher with a 1 s debounce and the same ignore rules (`DerivedData/`, `@__swiftmacro_`, `.git` lock pause). | Agents know which file they edited. A watcher adds races during multi-file edits. |
| **Compile + link + sign** | As in steps 4–6. Run serially (one `swift-frontend` at a time; fits the 16 GB / `-j 4` rule). Simulator: no signing needed beyond the linker's ad-hoc signature **[inferred]**. Catalyst and macOS: `codesign -f -s -`. Device: the developer identity. | Output goes straight to the client's `tmpPath` and the server sends `load(1) path`. Wait for `injected(1)`/`failed(2)` **on the same socket** with a timeout. |
| **Result for the agent** | Return the compiler errors (captured server-side) and the load/patch outcome. Then send `screenshot(8)` and read `screenshotData(9)` for an immediate render check. | Patch logs ("Rebound N symbols", size-change warnings) go to the app's **stdout** only. Loupe should also tail the simulator app's console (`simctl launch --console-pty` or `log stream`) to show them. |

What loupe gains over the GUI app: no `NSAlert`s, no Xcode-launch requirement, no `pbxproj` mutation, synchronous request → result semantics, and multiple simultaneous apps keyed by connection (InjectionNext has one "current" client).

Where the unchanged protocol falls short, so a phase-2 **loupe client** (an MIT fork of `InjectionNext.swift` + `SimpleSocket`) is worth it:
- `failed` has no reason and there are no request IDs;
- log lines aren't routed back to the server;
- there is no way to ask "which views are on screen" or to render one specific view;
- there is no explicit "redraw now" (the notification is the only hook).

A fork could add JSON-framed commands with IDs, return patch diagnostics (`Reloader.loadErrors`, size changes, symbols rebound) in the reply, and add render commands (host a named view in an offscreen `UIHostingController`, `ImageRenderer`/`drawHierarchy`). Keep the `InjectionImpl` engine untouched underneath.

Alternative with an even smaller host: **standalone mode** (InjectionLite inside the Simulator app) needs *no* host server at all for compiling, because the app compiles itself. Agents still need a control and result channel, though, and it puts compiler RSS inside the app process. Not recommended as the default, but it is a valid fallback when the host can't run.

### Could the same patch mechanism serve a headless Mac Catalyst render host?

**Mechanically yes**, with caveats:

- **Loading.** A Catalyst app is a native macOS process. `dlopen` of an arm64 dylib signed **ad-hoc** works if the host app runs without the hardened runtime, or with `com.apple.security.cs.disable-library-validation` **[inferred from the `Reloader.dyload` "different Team IDs" hint]**. Loupe's host is a dev tool, so it can be ad-hoc signed without the hardened runtime.
- **Patching.** fishhook, vtable patching, swizzling and the generics hook are architecture- and platform-agnostic Mach-O operations. `Reloader.injectionQueue` is `.main` under Catalyst (`#if os(macOS)` is false). `SwiftSweeper` seeds from `UIApplication.shared`. **[verified by the `#if` structure]**
- **Compile and link differences:**
  - Compile commands must come from a Catalyst build (`-target arm64-apple-ios<ver>-macabi`, `-sdk MacOSX.sdk`).
  - `extractLinkCommand` parses the platform as `MacOSX` from the SDK path and copies the `-target …-macabi` into the link, which is correct.
  - It adds only `-L <toolchain>/usr/lib/swift/macosx`. Autolinked iOS-only frameworks (UIKit) live under `MacOSX.sdk/System/iOSSupport/System/Library/Frameworks`, so loupe should add `-F $SDK/System/iOSSupport/System/Library/Frameworks -L $SDK/System/iOSSupport/usr/lib/swift`, or pass `-Xlinker -undefined -Xlinker dynamic_lookup` and suppress autolinking. **[inferred, needs a test]**
- **Signing quirk.** InjectionNext's client reports `MacOS` for Catalyst, and `NextCompiler.codesign` then wants a real identity. A loupe server should treat `MacOS` like `MacOSX` (ad-hoc).
- **Inject on Catalyst** looks for `macOSInjection.bundle`. Whether a macOS-platform bundle may load into a Catalyst process is **[unknown]**. With the InjectionNext SPM client linked this doesn't matter, because Inject skips loading when `InjectionClient` exists.
- **The real blocker isn't injection.** The user's app modules (and every SPM dependency) must *build for Mac Catalyst* and must be linked into the render host with `-interposable`. Many iOS apps don't compile for Catalyst (iOS-only APIs, binary xcframeworks without a macabi slice, `UIScreen`/`UIDevice` assumptions). A Catalyst render host also renders with macOS idioms unless it uses "Optimize for Mac" off, `UIUserInterfaceIdiomPad` scaling and similar settings, so pixels differ from the iPhone simulator.

  Recommendation: keep the **Simulator as the source of truth** for hot reload plus screenshot (the full, tested path). Treat a Catalyst host as an optional fast path for SwiftUI leaf views or design-system packages that already build for Catalyst. The same server code applies (platform `MacOS`, ad-hoc signing, the extra iOSSupport search paths), and no client changes are needed.

### Things to change or avoid

- Don't patch toolchains or project files automatically. Print the exact settings (`OTHER_LDFLAGS`, `EMIT_FRONTEND_COMMAND_LINES`, no WMO, no compilation cache) and let the user or agent apply them.
- Surface size-change and "symbols altered" warnings as **"restart required"** results. Agents should rebuild and relaunch automatically instead of retrying a blocked injection.
- Return compiler errors as structured diagnostics (`file:line:col`) parsed from the `swift-frontend` output, not as a log blob.
- Keep one compile at a time and cache `[source: args]` per platform and build. Invalidate the cache when the build's `Logs/Build` changes (new build), as InjectionLite does with `strikes`.
