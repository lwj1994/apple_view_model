# AppleViewModel

[![](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Flwj1994%2Fapple_view_model%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/lwj1994/apple_view_model)
[![](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Flwj1994%2Fapple_view_model%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/lwj1994/apple_view_model)
[![](https://img.shields.io/github/v/release/lwj1994/apple_view_model?label=release)](https://github.com/lwj1994/apple_view_model/releases)
[![codecov](https://codecov.io/gh/lwj1994/apple_view_model/branch/main/graph/badge.svg)](https://app.codecov.io/gh/lwj1994/apple_view_model)

> 📖 Changelog: [CHANGELOG](./CHANGELOG.md) · Releases: [GitHub Releases](https://github.com/lwj1994/apple_view_model/releases)

## 📌 Install the AI coding skill

Install the bundled AppleViewModel skill for Claude Code and other compatible
coding agents:

```bash
npx skills add https://github.com/lwj1994/apple_view_model --skill apple-view-model
```

The skill teaches the agent AppleViewModel's preferred spec-first resolution,
dependency, lifecycle, `@MainActor`, and ViewModel-owned Task patterns.

**AppleViewModel is a state-management, functional-module composition, DI, and automatic-lifecycle framework** for Apple platforms, with first-class SwiftUI and UIKit integration.

Core idea: **anything can be a ViewModel** — business state, repositories, network services, utility stores, page controllers. Subclass `ViewModel`, declare a `ViewModelSpec`, and you get shared instances with automatic lifecycle management. VMs can depend on other VMs, giving you full DI across modules.

- **Managed module composition**: `ViewModelSpec` declares how to build and identify a module. Retrieve instances with `binding.watch(spec)` / `binding.read(spec)`. Inside a VM, expose dependencies through computed properties that resolve from `viewModelBinding`.
- **Automatic lifecycle**: Every host holds a `ViewModelBinding`. Reference counting drives disposal — when the last host releases its reference, the VM's `onDispose` fires. The VM's lazy `taskScope` ties unstructured Tasks to the same lifecycle and cancels active work on disposal.
- **Default UI integration**:
  - SwiftUI: `@WatchViewModel` / `@ReadViewModel` / typed `StateViewModelSelector` / compatibility `StateViewModelValueWatcher`. `ViewModel` is itself an `ObservableObject`.
  - UIKit: `NSObject.viewModelBinding` — works on `UIViewController`, `UIView`, or any `NSObject`. Associated-object lifetime auto-disposes the binding.
- **Platforms**: iOS 16+; macOS 13+; tvOS 16+; watchOS 9+; visionOS 1+. Platform-specific UIKit and WatchKit code uses target-aware conditional compilation.
- **Swift**: Requires Swift 6.0+, full language mode and strict concurrency. ViewModel, binding, lifecycle, and registry APIs are `@MainActor`; logging and error reporting remain safe to call from any actor.

### Version Compatibility

Deployment target: **iOS 16+**. Swift 6 language mode with strict concurrency (`@MainActor`, `Sendable`).

### Why `@MainActor`?

`@MainActor` simplifies application state and interaction logic. AppleViewModel
keeps ViewModel state, bindings, the instance registry, reference counts,
notifications, and lifecycle transitions in one isolation domain, serializing
access to the UI-facing state and ownership graph. These operations are usually
short and directly serve UI on the main thread. Shared isolation reduces locks,
atomics, cross-actor synchronization, and `Sendable` plumbing, making synchronous
creation, notification, and disposal relationships easier to understand and maintain.

This does not mean expensive work belongs on the main thread. **Explicitly move
CPU-heavy computation and blocking work off the main thread**, then return to
MainActor to update state. A plain `Task {}` created in a MainActor-isolated
context inherits MainActor, and `taskScope.task` also runs there. Both support
asynchronous orchestration but do not themselves move work to the background.
Adding `async` / `await` alone does not move synchronous computation either.
Prefer `taskScope.io` for background computation and nonisolated async
work. It wraps `Task.detached` and accepts an async `@Sendable` closure; it
does not dispatch to a separate blocking-I/O queue. Its default priority is `.userInitiated` (equivalent to `.high`), the highest
nondeprecated named Swift Task priority. Pass a different `priority` when needed.
For long-running or high-volume synchronous blocking I/O, use a non-main
DispatchQueue or dedicated thread. A brief blocking call may be acceptable,
but do not rely on the Swift pool creating replacement threads when blocked.

| Workload | Execution approach |
| --- | --- |
| Independent CPU-heavy computation, such as large-data parsing or statistics | Prefer `taskScope.io`, backed by `Task.detached`, with immutable `Sendable` inputs and results. |
| A service that maintains mutable background state | Use a separate actor, perform work in its isolated methods, and `await` the result. |
| Long-blocking synchronous I/O or legacy APIs | Use a dedicated non-main queue or thread and bridge to async with a continuation or equivalent, avoiding the cooperative thread pool. |
| Native asynchronous I/O, such as network requests | Usually `await` directly. Suspension does not block the main thread, but expensive synchronous processing afterward still needs to leave MainActor. |

**An actor is an isolation domain, not a dedicated background thread.** Default
actors and detached tasks use the shared cooperative thread pool. Actors protect
background state but should not directly host long-blocking calls. APIs requiring
fixed thread affinity need a dedicated thread; a serial DispatchQueue does not
guarantee a fixed thread. See [Apple's responsiveness guide](https://developer.apple.com/documentation/xcode/improving-app-responsiveness)
and the [Actor execution model](https://developer.apple.com/documentation/swift/actor).

`nonisolated` does not guarantee background execution either. Synchronous methods
do not switch executors merely because they are nonisolated. In Swift 6.2, with
`NonisolatedNonsendingByDefault` enabled, plain `nonisolated async` methods can
retain the caller's isolation. Supported toolchains can use `@concurrent` to
explicitly run async computation on the concurrent executor; this library's
Swift 6.0-compatible examples use `taskScope.io`. Even inside a detached
task, calling a `@MainActor` method returns execution to MainActor. See the
[Swift 6.2 concurrency changes](https://www.swift.org/blog/swift-6.2-released/).

Background workers must not capture ViewModels, bindings, or their mutable state.
Manage ViewModel-owned tasks through `taskScope`, and make expensive computation
cooperate with cancellation. MainActor serialization does not make an entire async
method atomic: other tasks can change state across an `await`. Before applying a
result, check cancellation and, when relevant, whether the request is still current.

```swift
struct StatisticsState: Sendable {
    var total = 0
}

@MainActor
final class StatisticsViewModel: StateViewModel<StatisticsState> {
    init() { super.init(state: StatisticsState()) }

    func recalculate(values: [Int]) {
        let worker = taskScope.io {
            values.reduce(0, +)
        }

        taskScope.task { [weak self] in
            let total = await worker.value
            guard !Task.isCancelled else { return }
            self?.setState(StatisticsState(total: total))
        }
    }
}
```

`ViewModel.config`, `viewModelLog`, and `reportViewModelError` are the explicit
thread-safe exceptions: their configuration snapshot is lock-protected, so
background tasks and `@Sendable` callbacks can report activity without first
hopping to `@MainActor`.

## ViewModel-owned Task scope

Every ViewModel generation lazily owns one `ViewModelTaskScope`. Use it for
unstructured work whose result or side effects belong to that generation, such
as polling, `for await` listeners, refresh requests, or background calculations.
The scope is pure Swift and is disposed from `ViewModel.onDispose`; it does not
wait for object `deinit`, so cancellation still happens when another reference
temporarily keeps the disposed ViewModel object in memory.
Tasks started during construction are also cancelled if the initializer or
builder throws before the ViewModel can enter the registry.

| API | Execution | Use case |
|---|---|---|
| `taskScope.task(...)` | `@MainActor` | Async I/O, stream/listener loops, and applying results to ViewModel state. |
| `taskScope.io(...)` | Nonisolated; defaults to `.userInitiated` | Preferred for background computation and async work using only `Sendable` inputs/outputs; pass `sequential: true` to wait for earlier sequential `io` tasks in the same scope. |
| `taskScope.cancelAll()` | `@MainActor` | Cancel current work during data-source/session rebinding while keeping the same scope reusable. |

Only `io(sequential: true)` calls participate in a scope's sequence; the next
operation starts after the preceding sequential operation finishes, even when
it suspends or throws. Ordinary `io` calls, `task` calls, and other scopes run
independently. `sequential` defaults to `false`.
Do not await a new sequential task from within an earlier sequential task in
the same scope: the new task waits for the current one to finish, creating a cycle.

`cancelAll()` cancels current work and resets the sequence. New sequential calls
do not wait for old work to finish. Old tasks keep their existing ordering and
may overlap with the new sequence if they do not respond to cancellation.

Both creation APIs return the Task handle. Nonthrowing detached operations use
`await task.value`; throwing operations use `try await task.value`. Cancelling
the scope signals cancellation but does not forcibly stop the operation or
automatically discard its result. Check cancellation inside long-running work
and before applying results on MainActor.

A completed Task automatically removes its cancellation entry, so a long-lived ViewModel does not accumulate
finished handles.

```swift
@MainActor
final class FeedViewModel: StateViewModel<FeedState> {
    private let client: FeedClient

    init(client: FeedClient) {
        self.client = client
        super.init(state: FeedState())
    }

    func startRefreshing() {
        taskScope.task { [weak self, client] in
            do {
                while !Task.isCancelled {
                    let feed = try await client.fetchFeed()
                    try Task.checkCancellation()
                    self?.setState(FeedState(feed: feed))
                    try await Task.sleep(for: .seconds(30))
                }
            } catch is CancellationError {
                // Expected when this ViewModel is disposed.
            } catch {
                // Update feature error state when appropriate.
            }
        }
    }
}
```

Task lifetime follows these rules:

- Normal reference-count disposal cancels all active scope Tasks when the last
  owner releases a non-`aliveForever` ViewModel.
- Explicit `recycle` and `ViewModel.reset()` also cancel scope Tasks, including
  those owned by an `aliveForever` ViewModel.
- `aliveForever` deliberately skips zero-owner disposal, so its scope Tasks keep
  running until `cancelAll()`, `recycle`, or reset.
- Creating a scope Task after the ViewModel has already been disposed returns
  an immediately cancelled Task.

Cancellation is cooperative: reach a cancellation-aware `await`, call
`Task.checkCancellation()`, or inspect `Task.isCancelled` before applying a
result. Prefer `[weak self]`; a strong capture cannot prevent AppleViewModel's
logical disposal, but it can keep the Swift object in memory until the Task
actually responds to cancellation.

Use SwiftUI `.task` for work owned by a View's lifetime. A raw `Task {}` inside
a ViewModel is appropriate only when its lifetime is intentionally independent
from that ViewModel; otherwise create it through `taskScope`.

## Core resolution rules

> [!IMPORTANT]
> The default path is always **stable spec → `watch(spec)` / `read(spec)`**.
> A spec may contain a key or tag and should still be passed through these APIs;
> knowing cache identity is not a reason to bypass the spec.

- Use a stable, module-level `ViewModelSpec`, then resolve it with `watch(spec)` or `read(spec)`. These are the primary APIs for UI hosts, plain bindings, tests, and ViewModel-to-ViewModel dependencies.
- `watch` and `read` both create or reuse an instance, establish ownership, and observe handle disposal, including force-recycle. `watch` additionally listens to the ViewModel's own `notifyListeners()`.
- Prefer managed instances over global singletons. A feature, service, repository, coordinator, or domain capability should normally use an unkeyed spec with `aliveForever: false`; the binding graph then owns creation and disposal.
- Cached APIs are advanced, lookup-only escape hatches. They cannot create a missing instance and should not replace spec-based dependency resolution.
- Resolve ViewModels through computed properties rather than `lazy var` or stored references. This lets the next access observe an explicit recycle or an asynchronous lifecycle change.
- Never pass a resolved ViewModel instance between views, controllers, coordinators, or other ViewModels. Pass ordinary data or the spec and its identity arguments instead, then let each owner resolve the instance through its own binding. Passing the instance directly crosses the ViewModel's module boundary without establishing ownership, so the recipient can retain or use an object generation after AppleViewModel has disposed it.

## Installation

Swift Package Manager:

```swift
.package(url: "https://github.com/lwj1994/apple_view_model.git", from: "0.14.0")
```

Add `"AppleViewModel"` to your target dependencies.

### Architecture Example

The bundled skill includes an English, multi-file
[Instagram architecture example](./skills/apple-view-model/examples/instagram_architecture/README.md).
It demonstrates API, repository, feature-state, and startup-coordinator
ViewModels composed through stable specs and computed dependency properties.
The example is intentionally excluded from the Swift Package target.

## The three pieces

AppleViewModel's DI model: **Service (ViewModel) + Registration (Spec) + Container (Binding)**.

### 1. ViewModel — the service

Pick a base class:

| Base class | Use case |
|---|---|
| `ViewModel` | Lightest option. Has `listen` / `notifyListeners` / `update`. Good for pure services (Repository, Network, Cache, etc.) |
| `StateViewModel<State>` | Manages immutable state with `setState` / `listenState` / `listenStateSelect` |

Both are `ObservableObject`, so they slot directly into SwiftUI `@StateObject`.

```swift
struct CounterState: Equatable {
    var count: Int = 0
    var label: String = ""
}

@MainActor
final class CounterViewModel: StateViewModel<CounterState> {
    init() { super.init(state: CounterState()) }

    func increment() {
        setState(CounterState(count: state.count + 1, label: state.label))
    }
}
```

Any shared dependency — AuthService, ThemeStore, Logger — works the same way. Subclass `ViewModel`, register a spec.

### 2. ViewModelSpec — the registration

Declare how the VM is built and whether instances are shared. Specs are typically module-level constants.
Spec initializers are main-actor isolated, so mark a global spec `@MainActor`. The attribute is optional in a
target that uses default MainActor isolation, as new Xcode app targets do; without it, an unannotated global spec
fails to compile.

```swift
// Plain spec: one instance of this VM type per binding (private to each host)
@MainActor let counterSpec = ViewModelSpec<CounterViewModel> { CounterViewModel() }

// Intentional app-wide service: same key → same instance across all bindings.
// aliveForever skips automatic disposal at zero owners, but recycle/reset still dispose it.
@MainActor let authSpec = ViewModelSpec<AuthViewModel>(key: "auth", aliveForever: true) { AuthViewModel() }

// Parameterized spec: different key per argument, same-argument instances shared
@MainActor let userSpec = ViewModelSpecWithArg<UserViewModel, String>(
    builder: { UserViewModel(userId: $0) },
    key: { "user-\($0)" }
)
// Usage: binding.watch(userSpec("abc"))
```

Specs support scoped `overrideWith` / `runWithOverride` for tests. Nested and
out-of-order restore are safe, and overlapping async `runWithOverride` bodies
are task-local. `setProxy` / `clearProxy` remain as the legacy global fallback.

When a factory can fail, use `throwingBuilder` with the recoverable binding API:

```swift
@MainActor let profileSpec = ViewModelSpec<ProfileViewModel>(throwingBuilder: {
    try ProfileViewModel.load()
})

let profile = try binding.readThrowing(profileSpec)
```

Normal `watch` / `read` remain fail-fast for source compatibility.

Identity is the resolved ViewModel type plus its effective key. An unkeyed spec receives a private key from the resolving binding, so the same type is reused within that binding and isolated from other bindings. Use an explicit `key` only for intentional cross-binding sharing or multiple instances of the same type in one binding. `tag` is a grouping/lookup label and does not participate in identity. A key does not retain an instance; `aliveForever` only skips automatic disposal when its owner set becomes empty.

**The spec object, builder, and constructor arguments are not part of identity.**
Two different unkeyed specs for the same ViewModel type resolve to the same
instance within one binding. Calling an unkeyed argument spec with different
arguments does the same thing: the later builder does not run.

```swift
@MainActor let firstUserSpec = ViewModelSpec<UserViewModel> { UserViewModel(userId: "A") }
@MainActor let secondUserSpec = ViewModelSpec<UserViewModel> { UserViewModel(userId: "B") }

binding.read(firstUserSpec)   // Creates UserViewModel(userId: "A").
binding.read(secondUserSpec)  // Reuses that instance; does not build user B.
```

When an argument distinguishes instances, include it in the spec's key, as in
the parameterized `userSpec` above. Debug builds with
`ViewModel.config.isLoggingEnabled` warn when an unkeyed spec is called again
with a different plain value, such as another ID.

| Resolution pattern | Instance behavior |
| --- | --- |
| Same type, same binding, no explicit key | One instance, even with different specs or arguments. |
| Same type, different bindings, no explicit key | Separate instances. |
| Same type, equal explicit keys | Shared across bindings while the instance is alive. |
| Different types, equal explicit keys | Separate instances. |

### 3. ViewModelBinding — the container

Any scope that uses VMs holds a binding — it is the DI container for that scope.

#### SwiftUI

```swift
struct CounterView: View {
    @WatchViewModel(counterSpec) var vm: CounterViewModel
    var body: some View {
        Button("\(vm.state.count)") { vm.increment() }
    }
}
```

`@ReadViewModel` binds without subscribing (no rebuild on changes). Keep the
spec and use these property wrappers directly for normal SwiftUI resolution.

#### UIKit

```swift
final class MyViewController: UIViewController, ViewModelBindingRefreshable {
    private var vm: CounterViewModel { viewModelBinding.watch(counterSpec) }

    func viewModelBindingDidUpdate() {
        label.text = "\(vm.state.count)"
    }
}
```

`viewModelBinding` is on `NSObject`, so `UIView` and custom `NSObject` subclasses work too:

```swift
final class CounterView: UIView, ViewModelBindingRefreshable {
    private var vm: CounterViewModel { viewModelBinding.watch(counterSpec) }

    func viewModelBindingDidUpdate() {
        setNeedsLayout()
    }
}
```

#### Plain Swift / Tests

```swift
let binding = ViewModelBinding()
let vm = binding.watch(counterSpec)
vm.increment()
binding.dispose()  // reference count drops → VM auto-disposed
```

A subclass can override `onUpdate()` to refresh, as UIKit hosts do. It runs once
after a synchronous change has reached every listener, so it does not read
half-updated values. It runs again if the `onUpdate` of another binding then
changes something it watches, but not for a change that it makes itself. Use
[side-effect listeners](#side-effect-listeners) to react to each individual
change. SwiftUI views are invalidated at once and read the final values when they
render, so `withAnimation` also works around a change that a listener makes.

## VM-to-VM DI

The core value of a DI framework is one ViewModel injecting another. Every managed parent object generation lazily owns a stable dependency binding. It gives unkeyed children a parent-private identity, keeps resolved children alive for at least the parent's lifetime, and mirrors the parent's current root owners to those children in real time.

Expose dependencies through computed properties. Do not retain a nested ViewModel in `lazy var`, a stored property, or an ad-hoc cache: after explicit `recycle` or an asynchronous lifecycle race, the next property access must be able to resolve the current object generation.

```swift
// Module A: export a managed capability. It is not global by default.
@MainActor let sessionSpec = ViewModelSpec<SessionViewModel> { SessionViewModel() }
@MainActor let cartSpec = ViewModelSpec<CartViewModel> { CartViewModel() }

// Module B: inject it
@MainActor
final class OrderViewModel: ViewModel {
    var session: SessionViewModel { viewModelBinding.read(sessionSpec) } // call without bubbling
    var cart: CartViewModel { viewModelBinding.watch(cartSpec) }  // watch: child updates notify this parent
}
```

Modules A, B, C develop independently, each exporting their own specs. Getter declarations create nothing until accessed. Reference counting handles disposal: a child cannot die before a parent generation that owns it, but it can outlive that parent when another direct or parent path still owns it.

A keyed parent can be shared by several roots. When roots join or leave, its already-resolved children keep the same identity and receive source-aware owner updates. A root may own the same keyed child both directly and through one or more parents; releasing one path cannot remove the others. One synchronous propagation refreshes each root binding once, after every notification has been delivered, so the root of a diamond graph reads final values. Dependency notifications continue through every path: a parent business listener can receive both intermediate and final derived values as separate notifications.

Unkeyed identity is the resolved ViewModel type plus the current binding's private default key: repeated resolution of the same type reuses one instance within that binding, while different bindings remain isolated. Add an explicit key for cross-binding sharing or multiple instances of the same type in one binding. Every `aliveForever` spec must have an explicit key, whether resolved by a root binding or another ViewModel; a missing or computed-nil key fails fast before the builder runs, and the Store enforces the same invariant for internal factories.

### Optional build-time dependency warnings

**Recommended:** enable [`AppleViewModelLint`](#recommended-usage-lint) on app
and business targets for all four checks. Use the cycle-only plugin below when
only dependency diagnostics are needed. Both plugins are opt-in.

The package includes `AppleViewModelDependencyCheck`, an opt-in build tool
plugin. Enable it on each business target to scan that target's Swift source
files during builds:

```swift
.target(
    name: "MyFeature",
    dependencies: [
        .product(name: "AppleViewModel", package: "apple_view_model")
    ],
    plugins: [
        .plugin(name: "AppleViewModelDependencyCheck", package: "apple_view_model")
    ]
)
```

For an Xcode project, add the package, then add
`AppleViewModelDependencyCheck` under the app target's **Build Phases → Run
Build Tool Plug-ins**. The plugin supports both SwiftPM and Xcode targets.
Importing `AppleViewModel` alone does not enable scanning. SwiftSyntax is a
build-tool dependency only; it is not linked into the runtime library or app.
Package resolution can still download it even when the plugin is not enabled.
The scanner accepts SwiftSyntax 600.0.1 through 604.x so consumers can share a
compatible version with their other tooling dependencies.

For a potential cycle, the build succeeds and reports a warning with a cycle
path, followed by a source location for every dependency edge:

```text
/Project/A.swift:12:16: warning: AppleViewModel: potential dependency cycle: A -> B -> C -> A
/Project/A.swift:12:16: note: A -> B resolved here
/Project/B.swift:8:16: note: B -> C resolved here
/Project/C.swift:19:16: note: C -> A resolved here
```

The scanner recognizes instance calls to `viewModelBinding.read(spec)` and
`watch(spec)`, their throwing variants, and `self.viewModelBinding`. It resolves
explicitly typed specs, simple single-constructor builders, inline specs,
parameterized specs, and qualified specs such as `Specs.session` or `Self.spec`.
It joins declarations across files, including extensions and nested types, and
recognizes locally declared subclasses of `ViewModel` and `StateViewModel`.
Unresolved or ambiguous references are skipped. Repeated edges are deduplicated;
complex graphs report deterministic cycle witnesses rather than every possible
combination of paths.

These are **potential type cycles**, not proof of an instance ownership cycle.
The scan does not evaluate keys, conditions (including `#if`), builder execution,
or spec overrides. It does not follow arbitrary helper calls, binding/spec
aliases, type aliases, generated code, or declarations in other targets/modules;
inherited dependency bodies are not expanded for each subclass. An absence of
warnings is not proof of acyclicity. Runtime construction and ownership-cycle
checks remain enabled and unchanged. Invalid scanner invocation or unreadable
input fails the build instead of silently skipping the check.

### Recommended usage lint

Since 0.12.1, ordinary parameterized specs may omit `key` without a warning.
Use an argument-derived key when separate instances are intended. `aliveForever`
still requires an explicit key. The retired `parameterized-spec-key` entry in
`disabledRules` is accepted as a no-op for compatibility and can be removed.

We recommend `AppleViewModelLint` to enable the cycle check **and** these three usage
rules. Both plugins share the same scanner. The existing
`AppleViewModelDependencyCheck` continues to check cycles only; enable one of
the two plugins on a target to avoid duplicate cycle diagnostics.

```swift
plugins: [
    .plugin(name: "AppleViewModelLint", package: "apple_view_model")
]
```

In Xcode, select `AppleViewModelLint` in **Build Phases → Run Build Tool
Plug-ins**. All findings are warnings with file, line, and column positions.
Usage warnings also include a rule ID; cycle warnings include the dependency
path. They do not change runtime behavior or fail the build. See
[RULES.md](Plugins/AppleViewModelLint/RULES.md) for good and bad examples of
every rule.

| Rule ID | Warning |
| --- | --- |
| `cached-view-model` | The result of `read/watch(spec)`, a throwing variant, or a single cached lookup is saved in a stored/lazy property, a global variable, or an identified property assignment. Prefer a computed resolver property so recycle can be observed. |
| `alive-forever-key` | A spec explicitly sets `aliveForever` to `true` but omits `key` or provides literal `nil`. Single-expression constant closures are also recognized for argument specs. |
| `unmanaged-construction` | A locally identified ViewModel type is constructed outside the inline builder of a spec or factory and outside a recognized `ViewModelFactory.build/buildThrowing` method. Keep construction inside factories and resolve through bindings. |
| `dependency-cycle` | The existing potential type dependency cycle check. |

`cached-view-model` and `alive-forever-key` have safe automatic fixes. Apply them
with the `AppleViewModelLintFix` command plugin, which asks for permission to
write sources:

```sh
swift package --allow-writing-to-package-directory apple-view-model-fix
swift package --allow-writing-to-package-directory apple-view-model-fix --target MyFeature
```

In Xcode, right-click the project in the navigator and choose
**AppleViewModelLintFix**. A `lazy`, static, or global resolved property becomes a
computed property when its type is known from an annotation or the spec's
explicit generic argument, every access finds the same instance, and nothing sets
it or can use it after disposal. An `aliveForever` spec gets a key named after its
variable that the sources do not have yet. `--target` limits what is rewritten; the
rest of the package is still read, because it can use what a fix would change. The
plugin honors `.apple-view-model-lint.json` and prints the warnings that still need
a manual change. Review what it changed: it only knows what the sources show.

To turn off individual rules, create `.apple-view-model-lint.json` beside the
consumer's `Package.swift`, or in the Xcode project directory:

```json
{
  "disabledRules": ["cached-view-model"]
}
```

Omit the file or use an empty list to enable all rules. The configuration applies
to targets using `AppleViewModelLint` in that package/project; the cycle-only
plugin ignores it. Edits to an existing configuration invalidate the scan.
When adding or deleting this optional file, run `swift package clean` before
building again (in Xcode, use **Product → Clean Build Folder**); build systems
can cache the plugin plan and its input file list. Create the file before the
first plugin build to avoid that extra clean. To restore all rules without a
clean, keep the file and set `disabledRules` to an empty list. Invalid JSON or
unknown rule IDs fail the scan so misspellings cannot silently disable checks.

Usage lint is also syntax-based. It recognizes `viewModelBinding` and directly
declared `ViewModelBinding` / `HostedViewModelBinding` receivers, direct named
constructors, and contextual `.init` in annotated variable declarations. It
follows a value through `?:`, `??`, `if` and `switch` expressions, casts,
parentheses, and a closure that runs where it stands. It does not trace values
through local aliases, helpers, other expressions, or external modules. Computed
properties and local temporaries are not flagged as cached fields. Named helper
functions passed as builders are not followed; their constructor calls can still
warn. Dynamic key/aliveForever expressions are not evaluated, and intentional
unkeyed argument sharing remains valid. Runtime validation and lifecycle
management remain the final authority.

## Binding access APIs

### Primary: spec-based resolution (recommended)

Normal application code should keep a stable spec and use one of these APIs:

| API | Creates if absent? | Establishes ownership? | VM `notifyListeners()` | Handle disposal |
|---|---:|---:|---:|---:|
| `watch(spec)` | Yes | Yes | Yes | Yes |
| `read(spec)` | Yes | Yes | No | Yes |

Choose `watch` when ViewModel notifications should update the owner. Choose
`read` for lifecycle-bound access without subscribing to those notifications.
Use `watchThrowing` / `readThrowing` when builder failures, dependency-cycle
validation, or reset conflicts must be handled as recoverable errors; ordinary
`watch` / `read` intentionally fail fast for those failures.

Repeated spec resolution reuses a cached handle when the binding already owns
that handle directly, avoiding another registry lookup and duplicate ownership
registration. The explicit-key requirement for `aliveForever` is checked on
every call. A `watch` after a `read` still attaches its notification subscription,
and repeated `watch` calls do not duplicate it.
Unbind, recycle, handle disposal, binding disposal, and `ViewModel.reset()`
invalidate the relevant cached handles so the next resolution follows the
current ownership and instance generation.

### Advanced: cached lookup

> [!CAUTION]
> Do not use cached lookup as a substitute for spec-based dependency
> resolution. It reaches into an instance that another path must already have
> created, couples the caller to cache identity, creation order, and another
> owner's lifecycle, and cannot create a missing dependency. Use it only for an
> intentional cross-owner query of an existing cache entry.

| API | Creates if absent? | Establishes ownership? | VM `notifyListeners()` | Handle disposal |
|---|---:|---:|---:|---:|
| `watchCached(key:/tag:)` | No | Yes | Yes | Yes |
| `readCached(key:/tag:)` | No | Yes | No | Yes |
| `maybeWatchCached(key:/tag:)` | No; returns `nil` | Yes on hit | Yes | Yes |
| `maybeReadCached(key:/tag:)` | No; returns `nil` | Yes on hit | No | Yes |
| `watchCachesByTag(_:)` | No; returns all hits | Yes | Yes | Yes |
| `readCachesByTag(_:)` | No; returns all hits | Yes | No | Yes |

Single-result non-`maybe` lookups throw on a miss, and tag lookup can be
ambiguous when several instances share a tag. The source-compatible non-throwing
`maybe*` APIs return `nil` on lookup failure. Use `maybeWatchCachedThrowing`,
`maybeReadCachedThrowing`, or `ViewModel.maybeReadCachedThrowing` when unexpected
non-`ViewModelError` failures must be preserved. If the caller has a spec—even a
keyed or tagged spec—use `watch(spec)` / `read(spec)` instead.

Without either `key` or `tag`, a single-result cached lookup returns the most
recently created instance of the requested type still available in the shared
cache. This applies to the binding's read/watch/maybe variants and the static
`ViewModel.readCached` / `ViewModel.maybeReadCached` APIs. "Newest" means creation
order, not last access: reading an older instance does not make it newest.
Creating an instance or recycling the newest one can change the next result.
This behavior is supported and does not emit a deprecation warning.

A single-result tag query also returns the newest matching instance. In debug
builds with `ViewModel.config.isLoggingEnabled` enabled, multiple matches emit
an ambiguity warning; lookup still compares tags by equality and returns the
same result. Warnings are deduplicated per ViewModel type and tag: class-backed
tags use object identity, while Swift value tags use equality. Warning
bookkeeping does not call the tag's hash function, and reset
clears the warning history. A single match, an untagged lookup, an exact key
hit, or a tag-batch query does not emit this warning. Use an explicit key when
querying a specific cached instance, or a tag-batch API when all matches are
needed. If both key and tag are supplied, an exact key hit takes precedence;
only a missing key falls back to the tag query.

### Side-effect listeners

`listen`, `listenState`, and `listenStateSelect` use `read` internally and
automatically remove their side-effect subscriptions when the binding disposes
or explicitly unbinds that ViewModel.
Register them once for the relevant owner lifetime; do not put a `listen` call
in a repeatedly evaluated resolver property.

After `recycle`, they continue on the replacement once the same binding resolves
that type and key again. A binding that only listens has to call `read(spec)` to
follow it, for example in `onUpdate`. Do not register them again after a
`recycle`, or each callback runs twice.

State callbacks only run for accepted state transitions, so the replaced state
is always available. Registration does not dispatch an initial callback.

Reentrant updates are delivered in FIFO order. If a listener handling `0 → 1`
sets state to `2`, the remaining listeners receive `0 → 1` before listeners
receive `1 → 2`. The state itself changes immediately, so `vm.state` may already
be newer than the callback's `current` value; use the callback's arguments when
reacting to that specific transition. The synchronous dispatch is one propagation:
each root binding refreshes once, after the last transition has been delivered.
Disposing the ViewModel stops delivery and discards any queued transitions.

| API | Callback type |
| --- | --- |
| `listenState` | `(State, State) throws -> Void` — previous and current state |
| `listenStateSelect` | `(R, R) throws -> Void` — previous and current selected value |

```swift
binding.listenState(counterSpec) { previous, current in
    print("Count changed from \(previous.count) to \(current.count)")
}

binding.listenStateSelect(counterSpec, selector: { $0.count }) { previous, current in
    print("Selected count changed from \(previous) to \(current)")
}
```

Selected values use local `equals`, then global `ViewModelConfig.equals`, then
their `Equatable` implementation. A selected type without `Equatable`
conformance is supported when an explicit typed `equals` closure is supplied;
this applies to both ViewModel and binding listener APIs.

`State` or the selected `R` may itself be Optional. For example, callbacks for
`StateViewModel<String?>` receive `(String?, String?)`, and either value can be
`nil`. The separate `previousState` property remains `State?`, since it has no
previous transition to describe immediately after initialization.

**Source migration:** callback signatures previously added an extra Optional
to `previous`. Update explicit callback types from `(State?, State)` to
`(State, State)`, and from `(R?, R)` to `(R, R)` for selected values. Swift's
inferred callback parameters change too: for a non-optional `CounterState`,
replace `previous?.count` with `previous.count`. Keep Optional handling when
the state or selection itself is Optional. Access to the separate property,
such as `vm.previousState?.count`, remains valid.

## Lifecycle controls and ownership

- `binding.unbind(vm)` releases that binding's ownership and subscriptions for one instance. Other direct and parent paths remain active; the instance is automatically disposed only when its final owner leaves and `aliveForever` is false. A later `watch/read` attaches again. Explicit business listeners need to be registered again.
- `recycle(vm)` is a destructive global escape hatch: it removes every direct and parent owner path and disposes the shared object, including an `aliveForever` object. The next resolver-property access creates a fresh instance.
- `aliveForever` requires an explicit key at every resolution site and skips automatic disposal when ownership reaches zero; it does not prevent explicit `recycle` or `ViewModel.reset()`.
- `addDispose` registers cleanup for resources that a ViewModel owns. A block registered after disposal runs immediately, so late async setup does not leak. Dependencies can no longer be resolved in it; cleanup that needs one belongs in an `onDispose(_:)` override, before `super.onDispose(_:)`. Nothing can be resolved during `ViewModel.reset()`, so dispose the bindings first in a test.
- `ViewModel.reset()` force-disposes every cached generation (including retained instances), rejects reentrant creation while teardown is running, clears global configuration and lifecycle observers, and permits clean re-initialization.
- Direct and parent-propagated paths are source-aware. `onBind` runs for the first source of a visible binding id, and `onUnbind` for the last source.

Managed ownership updates commit the handle's sources and the ViewModel's owner
records before lifecycle or owner-change callbacks run. Dependency-cycle
validation and disposal tracking precede the first `onBind` callback, so
reentrant `watch(spec)` / `read(spec)` can resolve the same registered generation.
A rejected dependency edge does not emit bind/unbind callbacks. Tag batches
validate every edge before attaching; a failure releases only that batch's new
registrations, preserving pre-existing ownership and reentrant replacements.

There is no in-place instance replacement API. To obtain an independent instance, use a new explicit key. If replacing the shared cached generation globally is intentional, call `recycle(vm)` and let resolver properties call `watch(spec)` / `read(spec)` again. The cache miss creates a new handle and dependency tree; owner paths, `watch` subscriptions, and dependency edges are not migrated from the disposed object. Only the [side-effect listeners](#side-effect-listeners) of a binding continue on the instance that it resolves next.

Construction and dependency graphs are checked. Recursive construction, runtime ownership cycles, and every unkeyed `aliveForever` spec fail fast on the main actor. Failed initializers and builders cancel their owned Tasks, run registered `addDispose` cleanup, and roll back their dependency scopes, in this order, before the error escapes through `readThrowing/watchThrowing`. Other ViewModels that they used or created keep theirs. The failed ViewModel counts as disposed, so check `isDisposed` after an `await` in work that it started.

## Fine-grained observation

```swift
@ReadViewModel(userSpec) var vm: UserViewModel

StateViewModelSelector(
    viewModel: vm,
    selector: { $0.name }
) { name in
    Text(name)
}
```

Only the strongly typed selected value triggers a rebuild. Pass `equals` when
that selection needs a local comparison rule. Equality priority is local
selector `equals` → global `ViewModelConfig.equals` → Swift `Equatable`.
With an explicit `equals` closure, `StateViewModelSelector` also accepts a
selected type that does not conform to `Equatable`.

`StateViewModelValueWatcher` remains available for a list of untyped selectors.
Both selector views rebuild their subscriptions when the ViewModel generation
changes. Pair either one with `@ReadViewModel`, so `watch` does not add a broad
duplicate rebuild. Full-state equality remains local initializer `equals` →
global `ViewModelConfig.equals` → reference identity for class values.
Swift value states, including Optional states, are treated as changed without
an explicit local or global comparator; supply `equals` to deduplicate them.

## Pause / Resume

No provider is active by default. Add `AppPauseProvider` to pause update delivery while the app is in the background:

```swift
let binding = ViewModelBinding()
binding.addPauseProvider(AppPauseProvider())
```

While paused, `notifyListeners` calls accumulate; on resume, a single `onUpdate` flushes them.
`recycle` refreshes a paused binding at once, so that it resolves the
replacement. `AppPauseProvider` does not pause an app that is only inactive, for
example under a system alert, and an app with several scenes pauses when the last
one leaves the foreground.

`pause()` and `resume()` of a `BasePauseProvider` subclass have taken effect when
they return. A provider that implements the protocol itself is followed through
its stream, and so takes effect a moment later.

Providers may be shared by multiple bindings. Removing one provider detaches
only that binding's subscription, including any already-buffered events; it
does not dispose the shared provider. Call `provider.dispose()` when its owner
is finished with it. Subscribing to a disposed provider produces a finished
stream.

For UIKit page visibility, use `UIKitVisibilityPauseProvider` and call `pause()` / `resume()` from `viewWillDisappear` / `viewWillAppear`.

## Configuration

```swift
@main
struct MyApp: App {
    init() {
        ViewModel.initialize(
            config: ViewModelConfig(
                isLoggingEnabled: true,
                equals: { ($0 as? AnyHashable) == ($1 as? AnyHashable) },
                onError: { error, type in
                    // e.g. Crashlytics.crashlytics().record(error: error)
                }
            ),
            lifecycles: [DebugLifecycleLogger()]
        )
    }
    var body: some Scene { /* ... */ }
}
```

`onError` may throw; the framework catches that secondary failure and logs it
together with the original callback error so notification/disposal can continue.

## Testing

Tests must run single-threaded and in XCTest runner order:

```bash
swift test --no-parallel
```

Do not enable `--parallel`, test sharding, or concurrent suites. The registry,
global configuration, lifecycle observers, and spec proxies are mutable
process-global state that tests reset between cases.

To run the same coverage check as CI on macOS:

```bash
bash scripts/test-coverage.sh
```

This runs the tests serially with process-local debug logging enabled and exports
`.build/coverage.lcov`, excluding test code and generated build files.
Coverage reflects code compiled for macOS;
the separate iOS Simulator build checks compilation, not runtime coverage.
CI uploads the report to [Codecov](https://app.codecov.io/gh/lwj1994/apple_view_model)
on pushes and pull requests to `main`. The local script and Codecov project/patch
checks require **100% source line coverage**; upload errors also fail CI.

Fail-fast contracts are tested in isolated child processes, one at a time.
On coverage runs these use [LLVM continuous profiling](https://clang.llvm.org/docs/SourceBasedCodeCoverage.html#running-the-instrumented-program)
to retain counters after an expected trap; SwiftPM merges the child profiles
into the same report. The parent test suite still runs serially.

Repository setup: enable `lwj1994/apple_view_model` in Codecov and grant the
Codecov GitHub App access for PR checks. Uploads use
[GitHub OIDC](https://github.com/codecov/codecov-action#using-oidc), so no
`CODECOV_TOKEN` secret is needed. The badge appears after the first successful
upload from `main`.

```swift
func test_with_mock() {
    let restore = counterSpec.overrideWith(
        ViewModelSpec { MockCounterViewModel() }
    )
    defer { restore() }

    let binding = ViewModelBinding()
    let vm = binding.watch(counterSpec)
    XCTAssertTrue(vm is MockCounterViewModel)
    binding.dispose()
}
```

Keep constructor calls inside specs and resolve test instances through a `ViewModelBinding`; do not construct a managed ViewModel directly in a test body or retain one in a long-lived test property. Dispose the binding with `defer` so lifecycle behavior remains part of the test:

```swift
@MainActor
func test_counter() {
    let binding = ViewModelBinding()
    defer { binding.dispose() }

    let counter = binding.read(counterSpec)
    counter.increment()
    XCTAssertEqual(counter.state.count, 1)
}
```

Reset global state between tests:

```swift
override func setUp() {
    super.setUp()
    MainActor.assumeIsolated {
        ViewModel.reset()
    }
}
```

## License

Apache-2.0. See `LICENSE`.
