# Fixture patterns

All examples go in `Loupe/Fixtures.swift` inside `loupeFixtures(_ r: LoupeRegistry)`, within the file's
`#if LOUPE_FIXTURES` block (defined only when loupe compiles the file, so the app target never builds it). loupe compiles the file into its own module and adds `@testable import <App>`, so
`internal` app types are visible; don't write that import yourself. Helper types and sample data can sit in the
same file next to `loupeFixtures`; keep them out of the app target.

## Sample data

Put sample data next to the fixtures, or reuse the app's preview data if it already has some.

```swift
enum Sample {
    static let now = Date(timeIntervalSince1970: 1_767_225_600)   // 2026-01-01 00:00 UTC
    static let notes: [Note] = (1...3).map {
        Note(id: "note-\($0)", title: "Note \($0)", body: "Body of note \($0)",
             updated: now.addingTimeInterval(TimeInterval(-3600 * $0)))
    }
    static let longTitle = String(repeating: "Very long title ", count: 6)
}
```

- Fixed IDs and dates. Formatters follow `--locale`; pass a fixed `TimeZone` if the screen shows times.
- Include one fixture with the longest realistic strings and one with empty data.
- Never read real user data, the keychain, or files outside the app bundle.

## SwiftUI

```swift
r.add("Notes") { NotesView(model: NotesModel(notes: Sample.notes)) }

// ObservableObject / @Observable models passed through the environment
r.add("Account") {
    AccountView()
        .environmentObject(Session.fixture(signedIn: true))
        .environment(Theme.standard)
}

// The view sits inside a NavigationStack in the app: add it so the title and toolbar render
r.add("Notes.inNav") { NavigationStack { NotesView(model: .init(notes: Sample.notes)) } }

// Tab bar context
r.add("Home.tabs") { RootTabView(selection: .home, model: .fixture) }
```

### SwiftData

```swift
@MainActor
func sampleContainer() -> ModelContainer {
    let container = try! ModelContainer(for: Note.self,
                                        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    Sample.notes.forEach { container.mainContext.insert(NoteRecord($0)) }
    return container
}

r.add("Library") { LibraryView().modelContainer(sampleContainer()) }
```

### Core Data

Use the app's persistent container with an in-memory store (`/dev/null` URL), insert the objects, and pass
`viewContext` through `.environment(\.managedObjectContext, ...)` or the initializer.

### Sheets, alerts, popovers

A fixture shows one screen. To check a sheet's content, register the sheet's view as its own fixture. To check
that tapping a button presents something, use `loupe act <Fixture> tap "<label>"` and read the tree.

### Views that load data

```swift
// Bad: the render shows a spinner, because .task calls the network
r.add("Feed") { FeedView() }

// Good: the model is already in the state you want to see
r.add("Feed") { FeedView(model: FeedModel(state: .loaded(Sample.posts))) }
r.add("Feed.error") { FeedView(model: FeedModel(state: .failed("No connection"))) }
r.add("Feed.loading") { FeedView(model: FeedModel(state: .loading)) }
```

If the screen can't take its state from outside, add an initializer or a dependency parameter for it. That is
a normal testability change; keep the app's call sites unchanged by giving it a default.

## UIKit

The closure returns a `UIViewController`. loupe puts it in the render window and applies the device's size,
safe area and traits to it.

```swift
// Plain controller
r.add("Settings") { SettingsViewController(settings: .fixture) }

// The app shows it inside a navigation controller
r.add("Inbox") {
    let vc = InboxViewController(service: StubMailService(messages: Sample.messages))
    return UINavigationController(rootViewController: vc)
}

// Storyboard scene; configure before returning
r.add("Profile") {
    let vc = UIStoryboard(name: "Main", bundle: .main)
        .instantiateViewController(identifier: "Profile") as! ProfileViewController
    vc.user = .fixture
    return vc
}

// Nib-based
r.add("Detail") { DetailViewController(nibName: "DetailViewController", bundle: .main) }

// Tab bar
r.add("Root.tabs") {
    let tabs = UITabBarController()
    tabs.viewControllers = [UINavigationController(rootViewController: HomeViewController()),
                            UINavigationController(rootViewController: SettingsViewController())]
    return tabs
}
```

### A bare view or cell

```swift
@MainActor
func host(_ view: UIView, height: CGFloat? = nil) -> UIViewController {
    let vc = UIViewController()
    vc.view.backgroundColor = .systemBackground
    view.translatesAutoresizingMaskIntoConstraints = false
    vc.view.addSubview(view)
    var constraints = [
        view.leadingAnchor.constraint(equalTo: vc.view.safeAreaLayoutGuide.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: vc.view.safeAreaLayoutGuide.trailingAnchor),
        view.topAnchor.constraint(equalTo: vc.view.safeAreaLayoutGuide.topAnchor),
    ]
    if let height { constraints.append(view.heightAnchor.constraint(equalToConstant: height)) }
    NSLayoutConstraint.activate(constraints)
    return vc
}

r.add("MessageCell.long") {
    let cell = MessageCell(style: .default, reuseIdentifier: nil)
    cell.configure(with: Sample.messages[0].withBody(Sample.longTitle))
    return host(cell.contentView, height: 120)
}
```

For a table or collection view, render the whole controller with a stub data source instead of single cells
when you can: it catches self-sizing problems.

### Things that differ from the app at runtime

- `viewDidLoad`, `viewWillAppear` and `viewDidAppear` run as usual. Work started there that hits the network
  finds it blocked; inject a stub service.
- There is no `UIWindowScene`. Code that reads `view.window?.windowScene` gets `nil`; guard it.
- App delegate state is the real app's (the app launched normally in the host), but it never shows a window.

## `#Preview` blocks

`loupe list` also shows fixtures derived from `#Preview` blocks in the app target. Use them as they are when they
already show the state you need. Write an explicit fixture when you need a specific state or a stable name.

## Naming

`Screen` or `Screen.state`, letters, digits and dots only: `Checkout`, `Checkout.cardDeclined`,
`Onboarding.step3`. Names are case-sensitive.
