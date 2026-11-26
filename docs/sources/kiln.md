# Kiln (haplollc/Kiln)

Source studied: `vendor/Kiln` at `86abfd8` (merge of PR #4, 2026-11-05). `Kiln.version` = `"0.2.1"`.
Method: reading only. Nothing was built or run, so the behaviour described here comes from the code and has not been seen at runtime.
Notes on confidence: **[verified]** means I traced it through the code. **[inferred]** means it follows from the code, but I did not run it. **[unknown]** means the repo doesn't settle it.

## Summary

Kiln is an MIT-licensed SwiftUI interpreter that runs on the device. You give it Swift source, and it returns a live `AnyView` with real SwiftUI controls and real `@State`, with no compiler involved. It powers the "Run" button on code in Haplo AI's chat replies, so its target is model-written, self-contained apps (habit tracker, chess, expense tracker), not views that live inside an existing app.

- Pure Swift package with zero dependencies (`Package.swift` has no `dependencies`). It needs iOS 17, macOS 14, Mac Catalyst 17, visionOS 1 or tvOS 17, and it links SwiftUI, Combine and Charts.
- About 29k lines in total. It contains **two interpreters**:
  - **Engine 2** (`Sources/Kiln/Engine/`, 9,115 lines): the default since 0.2.0, and the only one worth studying.
  - **The legacy engine** (`SwiftParser.swift` 4,331 lines, `SwiftRunnerState.swift` 2,389, `ViewBuilder.swift` 2,100, `SwiftRunner.swift`, `Parser/`, `Interpreter/`, `Renderer/`, `Validator/`). It runs only the old "guided dialect" (`GameCanvas`, `.onTick`, `Storage`, …). `Kiln.run` sends code there when `KilnEngine.isLegacyDialect` matches one of those strings, or when `Kiln.engine = .legacy`.
- **Parser:** its own hand-written lexer and recursive-descent parser. It does **not** use swift-syntax.
- **Evaluator:** a tree-walking AST interpreter over a dynamically typed value enum (`KV`). It does **no type checking.**
- **Views:** a view body evaluates to a description tree (`KView`). `KRenderer` turns that tree into `AnyView`s through large `switch` tables. Each interpreted `View` struct is hosted by one real SwiftUI view (`KHostView`), whose `@StateObject KViewStorage` holds that instance's `@State`.
- **Host bridging is effectively absent in Engine 2.** The public `Kiln.register(...)` bridge writes to a table that **only the legacy engine reads** (details below). The only host hooks Engine 2 has are `Kiln.hostImageProvider` and name lookups against the main bundle (`Image("x")`, `Color("x")`, `Font.custom`).

## Architecture

```
Kiln.run(code)                         Sources/Kiln/Kiln.swift
 └─ KilnEngine.run                     Engine/KEEngine.swift      (nil → legacy SwiftRunner)
     ├─ KEParser.parse                 Engine/KEParser.swift      (KELexer → tokens → KEProgram AST, Engine/KEAST.swift)
     ├─ KInterpreter(program:)         Engine/KEInterpreter.swift (registers KType per decl, merges extensions,
     │                                                             runs top-level globals)
     ├─ findRoot                       ContentView › @main App › last #Preview › PreviewProvider ›
     │                                 "the View no other view uses" (string-count heuristic) › bare snippet
     └─ AnyView(KRootView(compiled))
          └─ KHostView(value: KStructValue, interp)       Engine/KERenderer.swift
               ├─ @StateObject KViewStorage   (@State/@StateObject/@AppStorage/@FocusState… boxes)
               ├─ interp.renderBody → runs `body` getter → KV(.view(KView)) tree
               └─ KRenderer.render(KView) → AnyView
                    ├─ .primitive(name,args,labels) → KRenderer.primitive  (giant switch on "Text","List",…)
                    ├─ .modified(base, KModifier)    → KModifiers.apply    (giant switch on "padding",…)
                    └─ .custom(KStructValue)         → nested KHostView (own storage, own identity)
```

| File | Lines | Role |
|---|---|---|
| `KELexer.swift` | 310 | Tokens, `KESyntaxError(message,line,col)` |
| `KEParser.swift` | 1171 | Recursive descent. Follows Swift's whitespace rules for operators, treats a `.member` at the start of a line as a continuation, takes only the first branch of `#if`, skips generic parameter clauses and `where`, and skips protocol bodies entirely |
| `KEAST.swift` | 281 | `KEExpr`, `KEStmt`, `KEPattern`, `KETypeRef`, `KETypeDecl`, `KEProgram` |
| `KEValue.swift` | 339 | `KV` value enum, `KBox` (variable storage, with an optional getter/setter and an `onChange` hook), `KBinding`, `KEnv` (scope chain of `[String: KBox]`), `KSelfContext`, `KLocation` (an lvalue path, so writes like `a[i].b += 1` reach the right storage), `KFunction` |
| `KEInterpreter.swift` | 1154 | `KType` (merged user type), statements, patterns, assignment through `KLocation`, `invoke`, `call`, `evalBuilder` (result-builder semantics) |
| `KEEval.swift` | 998 | Expressions, call dispatch (`evalCallInner`), members, `$x` projections, operators |
| `KEBuiltins.swift` | 1896 | Catalog of view and modifier names, standard library, constructors of built-in types, formatting, implicit members such as `.red` and `.title` |
| `KESwiftUI.swift` | 223 | `KNative` (Color, Font, Date, Angle, `implicit(name,args)`, shapes, paths, timers, `object(String, KRef<AnyObject>)`), `KModifier`, `KView` |
| `KERenderer.swift` | 1366 | `KViewStorage`, `KHostView`, `KRenderer` (primitives, ForEach rows, Picker, Navigation, Tab, shapes, Charts) |
| `KEModifiers.swift` | 718 | `KModifiers.apply`: about 120 modifiers, plus Charts modifiers |
| `KENetwork.swift` | 308 | `URLSession` calls that block on a `DispatchSemaphore` for up to 20 s. `JSONDecoder` decodes into user `Decodable` types |
| `KEEngine.swift` | 320 | Entry points, root detection, `KProbe` (headless validation) |

### Value model
`KV` is an `indirect enum` with these cases: `void`, `nilValue`, `bool`, `int`, `double` (Int and Double are kept separate), `string`, `array`, `dict`, `set`, `tuple`, `range`, `structV(KStructValue{type, fields:[String:KV]})`, `enumV`, `object(KObject)`, `function`, `type`, `view(KView)`, `binding(KBinding)`, `native(KNative)`.

- Structs are value types (a dictionary of fields that is copied).
- Classes are `KObject`, a reference with `fields` and a `PassthroughSubject` called `changed`.
- Equality and hashing imitate synthesized `Equatable`/`Hashable`.

### Evaluator
The evaluator is a classic AST walker that looks things up by string at runtime:

- **Variable lookup** walks the `KEnv` parent chain of dictionaries.
- **Calls** resolve in this order: a local variable, then a method on `self`, then a static method, then a stored closure, then a global function, then a user type's init, then an `extension` init on a built-in type, and finally `KBuiltins.callGlobal`.
- **Methods on built-in types** go through a large hand-written dispatcher (`KBuiltins.callMethod` and friends). It returns `(result, mutatedReceiver?)` so that mutating methods such as `append` and `toggle` write back through the receiver's `KLocation`.
- **Runaway protection:** every `entry {}` (a body evaluation or an event handler) gets a step budget, `fuel`. The default `budget` is 4,000,000, and `validate` uses its `fuel:` parameter, which defaults to 2,000,000. `maxCallDepth` is 160. Endless loops and runaway recursion become reported errors instead of hangs. **[verified]**

## How source → view works, step by step

1. **Run.** `Kiln.run(code)` calls `KilnEngine.run(code)` (`Engine/KEEngine.swift`). If the code matches the legacy dialect, it returns `nil` and `SwiftRunner.shared.run` takes over.
2. **Parse.** `KEParser.parse(code)` runs `KELexer.tokenize()`, strips `#if`, and calls `parseProgram()`, which produces a `KEProgram{types, functions, globals, previews, imports}`. A syntax error is formatted by `formatSyntaxError` as `"Line N: msg\n  N | <source line>"`.
3. **Build the interpreter.** `KInterpreter(program:)`:
   - `register` creates a `KType` for each declaration, including nested ones.
   - `applyExtension` merges extensions into user types, or into `builtinExtensions["View"/"Color"/…]` for built-in types.
   - Free functions go into `functions[name]`.
   - Top-level statements run. `@Observable` classes get the `ObservableObject` conformance added (`KEInterpreter.swift:192`).
4. **Pick the root.** `findRoot` chooses what to show (see the order in the diagram). If nothing qualifies, Kiln raises an error such as "No SwiftUI view found…" or "Couldn't tell which view to show among A, B…".
5. **Wrap the result.** `KilnResult(view: AnyView(KRootView(compiled)), consoleOutput:, errors: [])` is returned. At this point nothing has been evaluated yet; the view is lazy.
6. **Create the root instance.** When SwiftUI evaluates `KRootView.body`, it calls `interp.instantiate(ContentView)`, which builds a `KStructValue` from default field values and init arguments. The value is wrapped in `KHostView(value:interp:)`.
7. **Render the body.** `KHostView.body` then does three things:
   - `storage.prepare(value, interp)`, once per storage. Each `@State`/`@StateObject`/`@FocusState`/`@Namespace` field gets a `KBox` whose `onChange` sends `storage.objectWillChange`. `@AppStorage` gets a box that reads and writes `UserDefaults` under the key `"kiln.app." + key`.
   - `storage.setEnvironment(...)`, on every render. It fills in `@Environment` values (only `dismiss`/`presentationMode`, `colorScheme`, size classes, `locale` and `calendar`) and `@EnvironmentObject` values, which come from the `kilnObjects` environment dictionary keyed by type name.
   - `interp.renderBody(of:storage:tracker:)`. This builds a `KSelfContext(type, location, storage)` and runs the `body` getter. Reads of `self.x` resolve through `selfMemberLocation`, in this order: a storage box (State), then a computed property (getter run against the same `self`), then a stored field. `$x` resolves through `projection()` to a `KBinding` over the box.
8. **Evaluate the result builder.** `evalBuilder` handles builder blocks:
   - Each expression statement becomes a `KView`.
   - `if` becomes `.conditional(Bool, views)`, and `switch` becomes `.switchBranch(index, views)`.
   - A plain `for … in` is treated like a `ForEach`; the code says models write this.
9. **Build views.**
   - A call such as `VStack(...)` reaches `KBuiltins.callGlobal`. If the name is in `viewNames`, it returns `.view(.primitive("VStack", args, labels))`. The arguments are evaluated eagerly; trailing closures stay as `.function` values and are rendered later by `callBuilder`.
   - A method call on a view-like value goes to `viewMethod`. That function tries user `extension View` methods, then methods on the custom view struct, and otherwise returns `.view(.modified(base, KModifier(name,args,labels,line)))`. Any method name on a view that isn't a known value method becomes a modifier node (`callMethod`, near `KEEval.swift:836`).
10. **Turn descriptions into SwiftUI.**
    - `KRenderer.render`, for each node kind:
      - `.primitive` goes to `primitive(name, KArgs, line)`, a switch over about 70 names that builds the real SwiftUI view, always wrapped in `AnyView`.
      - `.modified` goes to `modified()`. A few cases are special (shape `fill`/`stroke`, `onDelete`/`onMove` on ForEach, `tag`, `.modifier(UserViewModifier())`, `toolbar`). Text-only modifiers are folded into `Text` so `Text + Text` keeps working. Everything else goes to `KModifiers.apply`, a switch over modifier names.
      - `.custom(struct)` becomes a nested `KHostView`.
    - **Children** are rendered by `renderList`, as `ForEach(Array(vs.enumerated()), id: \.offset)`. Static children are therefore identified by their position.
    - **ForEach rows** use `rowID` from the `id:` key path or from `Identifiable.id`. If the ids are not unique, Kiln falls back to indices.
    - **Branches** are distinguished by `.id("else")` on the false side of an `if`, and by `.id(caseIndex)` on `switch` branches.
11. **Bindings into controls.** `KRenderer` has helpers that turn a `KBinding` into a typed SwiftUI binding: `stringBinding`, `boolBinding` and `doubleBinding` return `Binding<String>`, `Binding<Bool>` and `Binding<Double>`. `Picker` uses `tag` values typed as `KV`.
12. **Events.**
    - Button actions, gestures, `onAppear`, `onChange`, timers (`KTimerReceiver`/`KTicker`) and `onReceive(Timer.publish)` all call `interp.perform(fn, args)`, which runs the code with a fresh fuel budget.
    - A write to a box fires `onChange`, which sends `storage.objectWillChange`, so only that `KHostView` evaluates its body again.
    - A write to a `KObject` field fires `didChange()` on its `changed` subject. Every `KHostView` whose last body evaluation read that object re-renders: `KReadTracker` records the objects read, and `storage.observe` subscribes to them.
    - A change to a global variable fires `onGlobalChange`, which bumps `KRootRefresher`, and the whole tree re-renders.
13. **Animation.** `withAnimation(anim) { … }` calls the real `SwiftUI.withAnimation` around the interpreted closure, so transitions and `.animation` behave natively (`KEBuiltins.swift:465`). **[verified]**

### State model, in short
- **`@State`, `@StateObject`, `@FocusState`, `@GestureState`, `@SceneStorage`, `@Namespace`:** a `KBox` inside the hosting `KHostView`'s `@StateObject KViewStorage`. Lifetime therefore follows SwiftUI's own identity rules, which is the README's main claim. **[verified]** `@GestureState` and `@Namespace` are only plain boxes; `matchedGeometryEffect` is not implemented (see Coverage). **[verified by grep]**
- **`@Binding`:** the child struct's field holds a `.binding(KBinding)`. Reads are unwrapped by `unwrapField`, and `$x` hands the binding through.
- **`@ObservedObject`, `@Bindable`, `@Observable` classes and `ObservableObject` with `@Published`:** all treated the same way. Any write to any field of a `KObject` invalidates every view that read *that object*. The tracking is per object, not per property as with real Observation, and `@Published` has no effect beyond that. **[verified]**
- **`@EnvironmentObject`:** `.environmentObject(x)` stores `x` in the `kilnObjects` dictionary under the name of its user type.
- **Custom `EnvironmentKey`s are not supported.** `environmentDefault` returns `nil` for any key other than the six built-in ones, and `.environment(\.key, v)` is honoured only for `\.colorScheme`. **[verified]**

## Bridging to host types

### What exists
**1. `Kiln.register`.** It is public and documented (`Sources/Kiln/Kiln.swift:197-210`):

```swift
@MainActor public static func register(_ name: String, _ fn: @escaping ([KilnValue]) -> KilnValue)
@MainActor public static func unregister(_ name: String)

public enum KilnValue { case number(Double), string(String), bool(Bool),
                        array([KilnValue]), object([String: KilnValue]), null }

// documented use:
Kiln.register("Haptics.play") { _ in
    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    return .null
}
// interpreted: Haptics.play()
```

**It does not work on Engine 2. [verified]** Here is why:
- `register` writes to `SwiftRunnerState.nativeBridges` (`Runtime/SwiftRunnerState.swift:152`). That table is read only at `SwiftRunnerState.swift:979` and `:1973`, both in the **legacy** interpreter. Nothing under `Engine/` refers to it.
- With the default `.automatic` engine, only code in the legacy dialect reaches the legacy interpreter.
- So `Haptics.play()` in normal code takes this path: `evalCallInner` sees `.member(.ident("Haptics"), "play")`, `isBuiltinTypeName("Haptics")` is true (the name is capitalized and unknown), and `KBuiltins.callStatic` falls through to `return .native(.implicit("play", []))`. The call **silently does nothing** and returns a symbolic value.
- Even on the legacy engine, the bridge passes only JSON-shaped data. It cannot take or return views, closures, bindings or host objects.

**2. `Kiln.hostImageProvider: ((String) -> Image?)?`.** It is used for `Image("name")` (`KERenderer.swift:542`) and in `KModifiers.swift:458`. It lets the host substitute runtime images by name.

**3. Implicit main-bundle resolution.** Kiln runs inside the host process, so these resolve against `Bundle.main`:
- `Image("asset")` (via `UIImage(named:)`; a missing asset shows an SF Symbol placeholder),
- `Color("AssetName")` (`KBuiltins.color`, falls through to `Color(s)`),
- `Font.custom("Family", size:)` (`KBuiltins.font`).

Asset-catalog colors and images, and registered fonts, from the host app therefore work. **[verified in code, not run]**

**4. `Kiln.randomSeed`, `KilnRandom(seed:)`.** These make runs deterministic and match native code with the same seed.

### What does not exist
There is no way for interpreted code to construct or call a compiled host type: no host `View`s (`DSButton(...)`), no `ViewModifier`s, no `ButtonStyle`s, no static design tokens (`Theme.spacing.m`, `Color.dsAccent` defined in compiled code), and no host models or services. The catalogs are closed: `KBuiltins.viewNames`, the `KRenderer.primitive` switch, the `KModifiers.apply` switch and the `KBuiltins.construct` switch are all `static let` or `switch`, with no registry. Unknown names behave inconsistently:

| Interpreted code | Result |
|---|---|
| `DSButton("Hi")` (unknown global call) | Runtime error `Cannot find 'DSButton' in scope` (`KBuiltins.construct` default) |
| `Theme.accent` (unknown static member) | **Silent** `.native(.implicit("accent"))`. Used as a color, it falls back to nothing or gray (`KBuiltins.staticMember` default) |
| `Haptics.play()` (unknown static call) | **Silent** `.implicit("play")` (`KBuiltins.callStatic` default) |
| `.dsCardStyle()` (unknown modifier on a view) | Warning "The .dsCardStyle() modifier isn't supported in Kiln yet, so it was skipped". The view renders without it (`KModifiers.swift:437`) |
| `@Environment(\.theme)` (custom key) | `nil` |

### Internal seams that a fork could use
These are the places where host bridging would fit if loupe forked Kiln:
- `KFunction.Kind.native(String, ([KV],[String?]) throws -> KV)` already exists for internal native callables.
- `KNative.object(String, KRef<AnyObject>)` already carries opaque host objects (DateFormatter, URLRequest, …) with a type name.
- `KView.Kind.image(Image)` is a precedent for "a ready-made SwiftUI value inside the description tree". A `.host(AnyView)` case would be a one-line addition to `KView.Kind` plus one line in `KRenderer.render`.
- `KRenderer.content(_:)`/`renderContent`, `action(_:)`, `stringBinding`/`boolBinding`/`doubleBinding` already adapt interpreted closures and bindings into what SwiftUI APIs take.
- The `default:` branches of `KBuiltins.construct`, `KBuiltins.callStatic`, `KBuiltins.staticMember`, `KModifiers.apply` and `KRenderer.primitive` are the exact places where a host-registry lookup would go.

## Coverage & gaps

**Language** (Engine 2) **[verified from the AST and evaluator, behaviour not run]**:
- **Types:** structs (memberwise or custom inits, `mutating`, `didSet`/`willSet`, `lazy`), classes and actors (actors are treated as classes), enums (raw values, payloads, `CaseIterable`, methods), extensions on user and built-in types (`extension View`, `extension Color { init(hex:) }`), nested types, subscripts.
- **Closures:** they capture by reference through shared `KBox`es.
- **Control flow:** `switch` with patterns, `where`, tuples and ranges; `if/guard/while let`; `if case`; `defer`; `do/catch/throw`; labeled `break`/`continue`; `fallthrough`; Swift 5.9 `if`/`switch` expressions.
- **Optionals and casts:** `?.`, `??`, `as?`/`is`.
- **Generics:** generic parameter clauses are **skipped**. Values are dynamic, so `struct Card<Content: View>` with `@ViewBuilder let content: () -> Content` likely works. **[inferred]**
- **Protocols:** accepted, but the body is skipped and conformance is never checked. Default implementations in protocol extensions most likely do not reach conforming types. **[inferred]**
- **Not supported:** user-defined property wrappers, user result builders, real async (`await` runs straight through, and `Task.sleep` warns and returns immediately), `async let`/TaskGroup, type checking of any kind.

**SwiftUI** (from `KBuiltins.viewNames` and the `KRenderer.primitive` switch):
- **Text and controls:** Text (with formatting that imitates LocalizedStringKey number formatting), Image, Label, Button, Toggle, Slider, Stepper, TextField/SecureField (`text:` or `value:format:`), TextEditor, Picker (segmented/menu/wheel), DatePicker, ColorPicker, ProgressView, Gauge, Link, Menu.
- **Shapes and gradients:** Spacer, Divider, the stock shapes, user `Shape`s with `path(in:)`, Path, the gradients.
- **Layout:** V/H/ZStack and their lazy versions, LazyV/HGrid, Grid/GridRow, ScrollView, ScrollViewReader.
- **Lists and containers:** List (`onDelete`/`onMove`), Form, Section, Group, GroupBox, DisclosureGroup, ControlGroup.
- **Navigation:** NavigationStack/View/SplitView, NavigationLink, `navigationDestination`, TabView/Tab.
- **Other:** GeometryReader, ForEach, AsyncImage (phases), ViewThatFits, ContentUnavailableView, LabeledContent, toolbar items, ShareLink, EditButton, TimelineView, Charts (Bar/Line/Point/Area/Sector/Rule/RectangleMark).
- `Canvas` draws nothing and logs a warning.
- **Modifiers:** about 120 are implemented. They include sheets, fullScreenCover, alerts, confirmationDialog, `.searchable`, `.refreshable`, swipeActions, contextMenu, presentationDetents, transitions, materials, built-in button, text-field, list and picker styles, and `.modifier(UserViewModifier())`, which expands the user modifier's `body(content:)`.
- **Accepted but no-op:** `accessibilityValue`/`Traits`, `sensoryFeedback`, `dynamicTypeSize`, `redacted`, `focused`, `textContentType`, `scrollTargetBehavior`, `onHover`, `presentationCornerRadius`, and others (`KModifiers.swift:415-419`).

**Notable gaps that matter for real app UIs [verified by grep, absent]:**
- `matchedGeometryEffect`, `PreferenceKey`/`onPreferenceChange`, `anchorPreference`, the `Layout` protocol, `alignmentGuide`/custom alignments, custom `ButtonStyle`/`LabelStyle`/`ToggleStyle` structs (`buttonStyle` handles only `.borderedProminent/.bordered/.borderless/.plain`), custom `EnvironmentKey`s, `@FocusState` focus movement (it is a box only), `scrollPosition`, `containerRelativeFrame`, `visualEffect`, `PhaseAnimator`/`KeyframeAnimator` (absent from the name tables).
- **UIKit:** none. There is no `UIViewRepresentable`/`UIViewControllerRepresentable` and no way to host UIKit views; the README says so. `UIKit` appears only behind `#if canImport(UIKit)`, for `UIImage(named:)` and semantic `UIColor` names.
- **Data and packages:** no SwiftData, no Core Data, no third-party packages, no `import` of anything real (imports are parsed and ignored).

## Limitations

- **No type checking.** Code that runs in Kiln may not compile, and code that compiles may behave differently. Examples: `Int`/`Double` coercion is lenient, protocol conformance is never checked, and unknown static members become symbols. "Renders in Kiln" is not evidence that "the app builds".
- **Silent degradation.** Modifiers Kiln doesn't know are dropped with a warning only. Unknown `Type.member` and `Type.call()` produce symbolic values with no error. A mockup can look plausible while differing from what compiled code would draw.
- **Runtime errors after mount do not reach the host.** `KilnResult.errors` holds only parse, compile and root-selection errors. A body that throws during rendering is replaced inline by `KErrorView` (a red label), and the message goes to `interp.errors`. That array is internal, and there is no public callback. `validate()` exists to make up for this by evaluating views headlessly and firing actions.
- **Main thread throughout.** `URLSession.shared.data(from:)` blocks the main thread on a semaphore for up to 20 s (`KENetwork.swift:62-70`).
- **Global singletons.**
  - `consoleSink` writes into `SwiftRunner.shared.consoleOutput`.
  - `hostImageProvider`, `randomSeed` and `engine` are static.
  - Several `KilnView`s share the console.
- **Re-running on every edit.** `KilnView(code:)` calls `Kiln.run` again on each change (`.task(id: code)`), which creates a new interpreter, `KType`s and root. Whether SwiftUI keeps the old `KHostView`'s `@StateObject KViewStorage` across that swap (same structural position, same type) is **[unknown]**. If it does, `prepare()` is guarded by `prepared = true`. Any `@State` added in the edit would then have no box: it would read and write the plain struct field and would not trigger re-renders. Existing state would carry over against the new type. A host should force a fresh identity per run (`.id(runNumber)`) unless it wants state to carry over on purpose and has fixed this.
- **Performance** **[no measurements in the repo]**:
  - Every body evaluation walks the AST again, does dictionary lookups by string through the scope chain, copies struct field dictionaries, and allocates a new `KView` tree. Each node is then wrapped in `AnyView`, which hides structure from SwiftUI's diffing.
  - Static children are identified by offset. Invalidation is per hosted view (good) but per object for classes (coarse).
  - Expect fine performance for forms, lists and dashboards of moderate size. Avoid it for large lists, heavy per-frame animation driven from interpreted timers, or Canvas-style drawing.
  - `Tools/KilnBench` records `ms` for each validation, but no results are committed.
- **Root heuristics are string-based.** "The view no other view uses" counts occurrences of `Name(` and `Name {` in the source, so names in comments or strings can mislead it.

### Error reporting
- **Syntax errors:** `Line N: <message>` plus a one-line excerpt of the source line, with no caret. A column is recorded in `KESyntaxError.col` but is not printed.
- **Runtime errors:** `KERuntimeError(message, line)`, displayed as `Line N: …`. Errors from built-ins get the line of the call they came from (`evalCall` fills it in). `KEThrown` reaches the user as "Uncaught error: …". Messages are deduplicated (`seen`).
- **Warnings** (`interp.warnings`) cover unsupported modifiers and views, `Task.sleep`, and soft problems.
- **`Kiln.validate(code, ticks:, fuel:)`** returns `KilnValidation{errors, warnings, renderedContent, hasView, isValid}`. `KProbe` walks the whole tree, builds every row and closure, fires every action once (each timer `ticks` times, at most 400 actions), and detects a blank screen by checking whether any visible primitive appeared.

### Test suite
`Tests/KilnTests` has 16 XCTest files with **346 `test…` methods**. About **306 target the legacy engine** (ParserFoundation 84, SwiftLexer 16, SwiftParser 33, SwiftRunnerInteractive 74, SwiftRunnerModifier 99). About **40 target Engine 2**:
- `KilnEngineTests` (7): every `Examples/Apps/*.swift` and `Examples/AppleIntelligence/*.md` must validate with no errors and produce rendered content, plus pinned regressions.
- `KilnValidateTests` (8).
- `*Repro.swift` files: Breakout, Calculator/Tip/Flashcards/Expenses/Quiz, Countdown, Dashboard, Map, Snake, Weather.

The more interesting check is **Kiln Lab** (`Lab/`, `Tools/iterate.sh`, `Lab/gen_native.py`, `Lab/report.py`). It is an XcodeGen iOS app that runs each example either **compiled natively** or **through Kiln**. A single UI test drives both and screenshots every step, and `report.py` writes a side-by-side diff report. The README claims 6/6 apps match native on every step, with 100% label match. **[claimed; not reproduced]**

## License
MIT, © 2026 Haplo LLC (`vendor/Kiln/LICENSE`). Loupe may copy, modify and ship a fork, provided the copyright and permission notice are kept.

## What loupe should take / change

### Could Kiln power an instant, zero-compile mockup mode in loupe's render host?
**Yes, as an explicitly approximate tier, and only with a fork or upstream patch for host bridging.** In its current form it suits *self-contained* mockups written in stock SwiftUI:
- Edit-to-pixels is roughly parse plus first body evaluation, likely tens of milliseconds for a screen. **[inferred, unmeasured]**
- It needs no `swiftc`, no linker and no dylib injection, which suits a shared 16 GB machine.
- It runs inside whatever process hosts it (simulator app, macOS app). Because it uses `Bundle.main`, putting it **inside the target app's own process or render host** gives it the app's asset-catalog colors, images and fonts for free.
- Real SwiftUI controls and state mean interactions (taps, sheets, navigation) behave as they would compiled. That is better than static snapshots for agent review loops.

Its *current* form is not enough for "mockups that use the app's real design system", because Engine 2 cannot reach compiled host types, and `Kiln.register` only works on the legacy engine.

### Two ways to get the real design system into mockups

**A. A source prelude, with no Kiln changes: interpret the design system's own source.** Kiln accepts several types per source and `extension View/Color/Font`. Loupe can concatenate the app's design-system files (tokens, `extension Color { static let dsAccent = Color("Accent") }`, small `View` components, `ViewModifier`s used through `.modifier(...)`) ahead of the agent's mockup. The order matters: types declared later replace earlier ones, the same as `Kiln.swiftSource(fromMarkdown:)` handling.
- Loupe should first run `Kiln.validate` on each design-system file, keep a record of which components "interpret cleanly", and offer only those in mockup mode.
- This breaks for components that use custom `ButtonStyle` structs, custom `EnvironmentKey` theming, PreferenceKeys, UIKit representables, matchedGeometry, property wrappers, or app models and services.
- In practice: tokens (colors, fonts, spacing constants) and leaf components probably work; complex containers probably don't. **[inferred]**

**B. Register compiled host types, which needs a loupe fork of Kiln.** `vendor/` must stay untouched, so this would be a separate loupe-owned fork or an upstream PR. Minimal additions, all at the existing seams listed above:

1. **Host view factories.** `Kiln.registerView("DSButton") { call in AnyView(...) }`, checked in `KBuiltins.callGlobal` before the `construct` fallback. It would produce a new `KView.Kind.host(name, args, labels)`, rendered in `KRenderer.render` by calling the factory with a `KilnCall`. The `KilnCall` needs public adapters around the existing internals:
   - `string(_:)`, `double`, `bool`, `color`, `font`,
   - `binding<String/Bool/Double/Int>(_ label:)` (wrapping `KBinding`),
   - `action(_ label:) -> () -> Void` (wrapping `interp.perform`),
   - `content(_ label:) -> AnyView` (wrapping `renderContent`, for `@ViewBuilder` slots),
   - `enumCase(_ label:) -> String?` (an `.implicit` name, or the case of a user enum), so that `DSButton("Save", style: .primary) { … }` maps onto the real `DSButton.Style.primary`.
2. **Host modifiers.** `Kiln.registerModifier("dsCardStyle") { view, call in AnyView(view.dsCardStyle(...)) }`, checked in the `default:` branch of `KModifiers.apply` before the warning. View-method dispatch already sends unknown names on views there.
3. **Host static values and tokens.** `Kiln.registerStatic("Theme.accent", .color(Theme.accent))` and `"DS.Spacing.m" → .double(16)`, checked in `KBuiltins.staticMember` and `callStatic` before the silent `.implicit` fallback. In loupe's strict mode the fallback itself should become an **error**, so typos and missing tokens are not silent.
4. **Host functions and objects.** Fix `Kiln.register` so that Engine 2 also uses it, in the `callStatic`/`callGlobalValues` fallbacks. Allow `.native(.object(typeName, KRef<AnyObject>))` values to cross the bridge, so fixtures and sample data from the app can be passed in.
5. **Environment injection.** Let the host seed custom environment values and `@EnvironmentObject`s (`kilnObjects` is already a `[typeName: KV]` dictionary), and wrap the root `AnyView` in the app's real `.environment(...)` theming, since host views are real SwiftUI and will read it.
6. **Diagnostics API.** Add a public `onDiagnostic` callback for `interp.errors` and `interp.warnings` raised *after* mount, with line numbers, plus a strict mode that turns "modifier skipped" and "unknown static member" into errors. Loupe needs these to tell the agent truthfully where the mockup diverges.
7. **Identity per run.** Wrap each run in `.id(runCounter)`, or deliberately implement state carry-over across edits keyed by type name and property name. The current behaviour here is undefined (see Limitations).

**Generating the registrations.** Writing these by hand doesn't scale. Loupe can generate a `LoupeKilnBridge.swift` from the app's design-system module, using `swift-symbolgraph-extract` or swift-syntax on the module's public `View` inits, `ViewModifier` extension methods, static token members and `CaseIterable`/`RawRepresentable` enums. It would be compiled **once** into the render host. After that, mockup iterations need zero compiles until the design system itself changes. Argument-label matching can reuse `KInterpreter.pick`'s label logic.

### Positioning inside loupe
- Treat Kiln as the **"instant sketch" tier**, labelled as approximate. Keep a real-compile tier (hot reload via InjectionNext or HotReloading, or a full build) as the source of truth.
- Promote a mockup to real code only after a typecheck or compile pass, because Kiln does no type checking.
- Pass `Kiln.validate`'s headless probe and the warnings list back to the agent as structured feedback. It is cheap and catches blank screens, throwing handlers and runaway loops.
- **Ideas worth taking even without Kiln:**
  - Kiln Lab's **native-vs-interpreted differential UI test**: the same scripted taps run against both, followed by a screenshot diff report. That suits a loupe fidelity harness.
  - `Kiln.swiftSource(running:inReply:)`: dependency-closure extraction of code blocks from agent replies.
  - Seeded randomness (`KilnRandom`, launch argument `-KilnRandomSeed`) for repeatable screenshots.
  - The headless "fire every action once" probe.
- **Things not to take:**
  - The legacy engine. It is dead weight for loupe's purposes.
  - The main-thread blocking networking. Mockups should use fixtures.
