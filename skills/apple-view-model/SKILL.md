---
name: apple-view-model
description: Use AppleViewModel in Swift 6 projects for state management, functional-module composition, dependency injection, automatic ViewModel and Task lifecycles, SwiftUI/UIKit bindings, ViewModel-to-ViewModel dependencies, sharing, pause/resume, build-time lint plugins, and tests.
---

# AppleViewModel Skill

AppleViewModel is the Apple-platform port of Flutter `view_model`'s core model:
a type-keyed registry, binding-based source-aware ownership, functional modules
composed as ViewModels, and automatic disposal. Preserve that mental model while
adapting UI integration and error behavior to Swift.

## Source of truth

- Public API and examples: [repository README](../../README.md)
- Dependency version: latest stable [GitHub Release](https://github.com/lwj1994/apple_view_model/releases)
- Runtime behavior: `Sources/AppleViewModel/`
- Contract tests: `Tests/AppleViewModelTests/`
- Skill-local sharing example: `examples/sharing_example.swift`
- Architecture example: `examples/instagram_architecture/README.md` — a
  multi-file Instagram-style app composed from API, repository, user, feed,
  post-detail, comment, and startup-coordinator ViewModels.
- Conceptual upstream: Flutter `view_model` README and skill

If this skill conflicts with the repository README or tests, follow the current
repository and update the skill.

## Trigger conditions

Use this skill when:

- Code imports `AppleViewModel` or uses `ViewModel`, `StateViewModel`,
  `ViewModelSpec`, `ViewModelBinding`, `@WatchViewModel`, or `@ReadViewModel`.
- The task concerns state, DI, module composition, lifecycle, sharing,
  ViewModel-owned Tasks, concurrency, pause/resume, SwiftUI/UIKit integration,
  build-time dependency/usage checks, or AppleViewModel tests.

## Resolution decision order (must follow)

1. Keep a stable, module-level `ViewModelSpec`. Do this for UI hosts, plain
   bindings, tests, and ViewModel-to-ViewModel dependencies.
2. Resolve that spec with `watch(spec)` when ViewModel notifications should
   update the owner, or `read(spec)` when lifecycle-bound access should not
   listen to the ViewModel's own notifications. Both APIs create/reuse, bind,
   and observe handle disposal, including force-recycle.
   Never pass the resolved ViewModel instance to another view, controller,
   coordinator, or ViewModel. Pass ordinary data or the spec and its identity
   arguments; the receiving owner must resolve through its own binding so its
   ownership and lifecycle are represented in the binding graph.
3. Use `watchThrowing` / `readThrowing` with a spec `throwingBuilder` when the
   caller must recover from builder, cycle-validation, or reset-conflict errors.
   Ordinary `watch` / `read` intentionally remain fail-fast.
4. Use a cached API only when the task explicitly requires an advanced
   cross-owner query of an instance already created elsewhere. Cached APIs
   cannot create a missing dependency and must not be suggested as normal DI.

A key or tag on a spec does not change this order. Pass the keyed/tagged spec to
`watch` or `read`; knowing cache identity is not a reason to bypass the spec.

## Core model

- Any functional unit can be a ViewModel: UI state, service, repository,
  coordinator, cache, or domain capability.
- Prefer managed instances over global singletons. Default specs to no `key` and
  `aliveForever: false`; let the binding graph own creation and disposal.
- `ViewModel` is the light business/lifecycle base with `listen`,
  `notifyListeners`, `update`, `addDispose`, `taskScope`, and
  `viewModelBinding`.
- `StateViewModel<State>` adds immutable state, `setState`, `previousState`,
  `listenState`, and `listenStateSelect`.
- `ViewModelSpec<VM>` is a factory declaration, not the instance itself.
- `ViewModelBinding` is the owner/container used by SwiftUI, UIKit, NSObject,
  plain Swift hosts, and tests.
- ViewModel, binding, lifecycle, and registry APIs are `@MainActor`.
  `ViewModel.config`, `viewModelLog`, and `reportViewModelError` are explicit
  thread-safe `nonisolated` exceptions.

## Main-actor concurrency policy

`@MainActor` simplifies application state and interaction logic by serializing
ViewModel state, the binding graph, reference counts, notifications, and lifecycle
transitions in one isolation domain. This reduces locks, cross-actor synchronization,
and `Sendable` plumbing. Preserve this architecture boundary; do not make ViewModels
or bindings concurrently mutable to support background computation. Serialization
does not make an entire async method atomic: after an `await`, check cancellation,
request validity, and any relevant state changes.

**Explicitly move expensive computation and blocking work off the main thread.**
`@MainActor` does not mean all business work belongs there. A plain `Task {}` created
in a MainActor-isolated context inherits MainActor; `taskScope.task` also runs on
MainActor. They support asynchronous orchestration, not an automatic switch to a
background executor. `Task {}` itself creates an unstructured task.

Prefer `taskScope.io` for background computation and nonisolated async
work. It wraps `Task.detached` and accepts an async `@Sendable` closure; it
does not dispatch to a separate blocking-I/O queue. It defaults to `.userInitiated` (equivalent to `.high`), the highest
nondeprecated named Swift Task priority; callers may override `priority`. Keep
long-running or high-volume blocking synchronous I/O on a non-main queue or
dedicated thread. Brief blocking calls may be acceptable; do not assume the
Swift pool creates replacement threads when blocked.

Choose execution based on the workload:

- **Independent CPU computation:** Prefer `taskScope.io`, whose cancellation
  is managed by the ViewModel generation. The underlying API is `Task.detached`
  (not `Task.detach`). Capture only immutable `Sendable` inputs and return `Sendable`
  results; never capture a ViewModel, binding, or their mutable state. Expensive loops
  should check cancellation. Raw detached tasks do not automatically inherit their
  creator's cancellation and require explicit lifecycle management.
- **Services with mutable background state:** Use a separate actor, perform computation
  in its isolated methods, and `await` calls from MainActor. An actor is a serial
  isolation domain, not one dedicated thread per actor. Default actors use the shared
  cooperative thread pool and can be reentered across `await`; they do not provide
  exclusive execution for an entire async workflow.
- **Long-blocking synchronous I/O or legacy APIs:** Use a dedicated non-main
  DispatchQueue or thread and bridge to async with a continuation or equivalent.
  Wrapping blocking calls in `Task.detached` or a default actor still occupies the
  cooperative thread pool; neither is a dedicated blocking-thread container. APIs
  requiring fixed thread affinity need a dedicated thread, since a serial queue does
  not guarantee a fixed thread.
- **Native asynchronous I/O:** Usually `await` directly; suspension does not block the
  main thread. Expensive synchronous parsing, decoding, or other processing afterward
  still needs to move off MainActor.
- **`nonisolated` does not mean background execution:** Synchronous methods do not
  switch executors merely because they are nonisolated. In Swift 6.2, with
  `NonisolatedNonsendingByDefault` enabled, plain `nonisolated async` methods can
  retain the caller's isolation. Where supported, use `@concurrent` to explicitly run
  async computation on the concurrent executor. Keep Swift 6.0-compatible examples
  on `taskScope.io` or a separate actor. Even inside a detached task, calling
  a `@MainActor` method returns execution to MainActor; check the isolation of the
  expensive function itself.

Once results return, check cancellation and request validity on MainActor before
updating state. Executor selection and lifecycle management are separate concerns:
when using an actor or `@concurrent`, still manage ViewModel-owned asynchronous
orchestration through `taskScope.task`.

References: [Apple's responsiveness guide](https://developer.apple.com/documentation/xcode/improving-app-responsiveness),
[Actor execution model](https://developer.apple.com/documentation/swift/actor),
and [Swift 6.2 concurrency changes](https://www.swift.org/blog/swift-6.2-released/).

## ViewModel-owned Task scope

Treat the lazy `taskScope` as the default creation path for unstructured work
whose result or side effects belong to one ViewModel generation.

- One `ViewModelTaskScope` is owned by each object generation. It is disposed
  synchronously from `ViewModel.onDispose`, not inferred from object `deinit`.
  A failed initializer or builder also cancels Tasks started in that scope.
- `task(...)` creates a main-actor Task for async I/O, listener loops, and state
  application. `io(...)` is the preferred background worker, defaults
  to `.userInitiated`, and accepts
  only `Sendable` captures/results; never capture a ViewModel or binding there.
- Pass `sequential: true` to `io(...)` to wait for earlier sequential `io` tasks
  in the same scope. Ordinary `io` calls, `task` calls, and other scopes do not
  join that sequence. The default is `false`. A cancelled or throwing predecessor
  releases the next task once its result is complete.
  Do not await a new sequential task from within a sequential task in the same
  scope; the tasks would wait for each other indefinitely.
- Both APIs return the Task handle. Completed Tasks unregister automatically,
  preventing finished handles from accumulating in long-lived ViewModels.
- `cancelAll()` cancels current work without disposing the scope, so the same
  ViewModel can start fresh listeners after a data-source or session rebind.
  It also resets the IO sequence: new sequential calls do not wait for old work.
  Old tasks retain their ordering and may overlap with new work if they ignore
  cancellation; resetting the sequence does not forcibly interrupt them.

```swift
taskScope.task { [weak self] in
    let result = try await loadResult()
    try Task.checkCancellation()
    self?.setState(result)
}
```

For background computation, capture Sendable input and apply results on MainActor:

```swift
let worker = taskScope.io {
    try Task.checkCancellation()
    let total = values.reduce(0, +)
    try Task.checkCancellation()
    return total
}
taskScope.task { [weak self] in
    let total = try await worker.value
    try Task.checkCancellation()
    self?.setState(total) // Assuming State is Int.
}
```

Nonthrowing operations use `await worker.value`; throwing operations use
`try await worker.value`. Scope cancellation signals the worker but does not
forcibly stop it or automatically discard its result. Check cancellation during
long computations and before publishing results. Awaiting `.value` alone does
not propagate the waiting Task's cancellation to the worker.

Lifecycle rules:

- Zero-owner disposal cancels active Tasks for ordinary managed ViewModels.
- `recycle` and `ViewModel.reset()` cancel them for every ViewModel, including
  `aliveForever`; after disposal, any newly created scope Task is cancelled
  immediately.
- An `aliveForever` ViewModel skips zero-owner disposal, so its Tasks continue
  until `cancelAll()`, recycle, or reset.

Swift cancellation is cooperative. Task bodies should reach cancellation-aware
`await` points, call `Task.checkCancellation()`, or inspect
`Task.isCancelled` before applying results. Prefer `[weak self]`: logical
ViewModel disposal does not require Swift `deinit`, but a strong Task capture
can extend the disposed object's memory lifetime. Use SwiftUI `.task` for
View-owned work; use raw `Task {}` inside a ViewModel only when its lifetime is
intentionally independent from that ViewModel.

## Identity, sharing, and retention

- Identity is the resolved ViewModel type plus the effective `key`. The spec
  object, builder, constructor arguments, builder's runtime result, and `tag`
  do not participate. Two different unkeyed specs of the same resolved type,
  or one unkeyed arg-spec called with different arguments, resolve one instance
  within a binding; the second builder does not run. Encode distinguishing
  arguments in an explicit key when separate instances are required. Debug builds
  with logging enabled warn when an unkeyed arg-spec is called again with a
  different plain value.
- With no explicit key, one binding reuses one instance per resolved ViewModel
  type and remains isolated from other bindings.
- Use a key for intentional cross-binding sharing or multiple instances of the
  same type in one binding.
- For temporary sharing across sibling pages or independent bindings, let every
  participant resolve the same keyed spec with `watch/read`. Their bindings
  collectively define the local lifetime; the instance auto-disposes after the
  final participant unbinds.
- `tag` is only a grouping/lookup label.
- A key does not retain an instance.
- `aliveForever` only skips automatic disposal when ownership reaches zero.
  Explicit `recycle` and `ViewModel.reset()` still dispose it.
- Every `aliveForever` spec requires an explicit key, whether it is resolved by
  a root binding or another ViewModel. Swift fails fast before calling the
  builder when the key is missing or computes to `nil`; the Store enforces the
  same invariant for internal factories.

Mark global specs `@MainActor`: spec initializers are main-actor isolated, so an
unannotated global spec fails to compile unless the target uses default MainActor
isolation.

```swift
// Managed by one resolving binding by default.
@MainActor let catalogSpec = ViewModelSpec<CatalogViewModel> { CatalogViewModel() }

// Explicit app-wide sharing and retention, only when required.
@MainActor let sessionSpec = ViewModelSpec<SessionViewModel>(
    key: "app-session",
    aliveForever: true
) { SessionViewModel() }
```

Parameterized factories use `ViewModelSpecWithArg` and
`ViewModelSpecWithArg2...4`. Prefer a key derived from arguments when equal
arguments are intended to share.

## Choosing a binding

| Context | Recommended API | Lifecycle |
| --- | --- | --- |
| SwiftUI broad rebuild | `@WatchViewModel(spec)` | Binding host follows the view wrapper. |
| SwiftUI access without broad rebuild | `@ReadViewModel(spec)` | Bound, no VM-wide subscription. |
| SwiftUI selected fields | `@ReadViewModel` + `StateViewModelSelector` | Strongly typed selector owns fine-grained observation. |
| UIKit / NSObject | computed property using `viewModelBinding.watch/read` | Associated binding follows the host. |
| Plain Swift / tests | `ViewModelBinding()` | Caller must call `dispose()`. |

Always use a computed resolver property for UIKit/NSObject hosts:

```swift
@MainActor
final class OrdersController: UIViewController, ViewModelBindingRefreshable {
    private var orders: OrdersViewModel { viewModelBinding.watch(ordersSpec) }

    func viewModelBindingDidUpdate() {
        render(orders)
    }
}
```

## Primary binding APIs (recommended)

| API | Creates? | Owns on hit? | VM notifications | Handle disposal |
| --- | ---: | ---: | ---: | ---: |
| `watch(spec)` | Yes | Yes | Yes | Yes |
| `read(spec)` | Yes | Yes | No | Yes |

`watchThrowing(spec)` / `readThrowing(spec)` preserve the same ownership and
notification semantics while surfacing recoverable factory/cycle/reset errors.
Declare a fallible factory with `ViewModelSpec(throwingBuilder:)`. Do not replace
ordinary resolution with the throwing form when no recovery path is needed.

Repeated spec resolution reuses a binding's cached handle only while both the
handle and ViewModel retain that binding's direct ownership. Propagated parent
ownership alone is insufficient. Keep resolver getters: recycle, detach, and
reset invalidate cached generations, and binding disposal clears the cache.
Switching from `read` to `watch` still installs the notification subscription;
repeated `watch` calls do not duplicate it. Every spec call still validates
that `aliveForever` has an explicit key.

## Cached lookup APIs (advanced)

Do not replace a stable spec with cache lookup. These APIs couple the caller to
another path's creation order, cache identity, and lifecycle, and cannot create
a missing dependency. Show them only for an intentional query of existing
cross-owner state.

| API | Creates? | Owns on hit? | VM notifications | Handle disposal |
| --- | ---: | ---: | ---: | ---: |
| `watchCached(key:/tag:)` | No | Yes | Yes | Yes |
| `readCached(key:/tag:)` | No | Yes | No | Yes |
| `maybeWatchCached` | No | Yes on hit | Yes | Yes |
| `maybeReadCached` | No | Yes on hit | No | Yes |
| `watchCachesByTag` | No, all hits | Yes | Yes | Yes |
| `readCachesByTag` | No, all hits | Yes | No | Yes |

Non-`maybe` single-result cached lookups throw on a miss. Without a key or tag,
a single-result lookup returns the newest instance of the requested type still
in the shared cache by creation order. Reading an older instance does not make
it newest; creating or recycling an instance can change the next result. This
is supported behavior and emits no deprecation warning.

A single tag lookup returns the newest matching instance. In DEBUG builds with
`ViewModel.config.isLoggingEnabled`, multiple matches emit a diagnostic. Matching
uses tag equality; warning deduplication uses the VM type plus class tag object
identity, or value equality for value tags, according to `AnyHashable.base`.
Diagnostics do not hash tags, and reset clears the warning history. Prefer an
explicit key for a particular instance or a batch API for every match.
The source-compatible non-throwing
`maybeWatchCached` / `maybeReadCached` APIs return `nil` on lookup failure. Use
their `*Throwing` counterparts when unexpected non-`ViewModelError` failures
must be preserved.

`listen`, `listenState`, and `listenStateSelect` are binding-owned side effects.
They resolve through `read` and end when the binding is disposed or unbinds the
ViewModel. After `recycle`, they continue on the replacement once the same
binding resolves that type and key again. A binding that only listens calls
`read(spec)` for that, for example in `onUpdate`. Do not register them again
after a `recycle`, or each callback runs twice. Never place a `listen` call in a
repeatedly evaluated resolver property.

## Response pattern for implementation requests

- Default every normal resolution example to a stable spec, using SwiftUI
  wrappers or binding `watch(spec)` / `read(spec)` as appropriate for the host.
- In SwiftUI, use `@WatchViewModel` or `@ReadViewModel` directly. Configure
  parameterized specs in the view initializer. Both wrappers already resolve
  through their `wrappedValue` getter on every access and manage binding
  ownership, observation, and disposal. Do not prescribe an additional getter
  or custom binding host for either wrapper.
- Ordinary binding `watch` / `read` calls return instances; assigning the result
  to a stored property does not make it resolve again on access. For UIKit and
  ViewModel dependencies, use computed resolver properties that call
  `viewModelBinding.watch/read(spec)` instead of caching the resolved instance.
- Preserve spec-based resolution in refactors and migrations. Never introduce a
  cached API merely because a key or tag is available.
- Show cached lookup only when the user explicitly needs an already-created
  cross-owner cache entry, and state that absence, creation order, tag
  multiplicity, and the other owner's lifecycle are part of the contract.
- Default ordinary modules to an unkeyed spec with `aliveForever: false`; add a
  key or retention only when sharing or retention is intentional.
- Prefer keyed, binding-scoped sharing over `aliveForever` when the instance
  only needs to live while one or more participating pages are alive.
- Preserve the `@MainActor` boundary. If an operation needs background
  execution, isolate only its `Sendable` workload and return the result to the
  ViewModel instead of making ViewModel or binding state concurrent.
- Bind every ViewModel-owned unstructured Task with
  `taskScope.task` / `taskScope.io`, and make it cooperate with
  cancellation before applying results.

## ViewModel-to-ViewModel composition

Expose dependencies through computed resolver properties. Do not retain a
nested ViewModel in `lazy var`, a stored property, or an ad-hoc cache.

```swift
@MainActor let cartSpec = ViewModelSpec<CartViewModel> { CartViewModel() }
@MainActor let pricingSpec = ViewModelSpec<PricingViewModel> { PricingViewModel() }

@MainActor
final class CheckoutViewModel: ViewModel {
    var cart: CartViewModel { viewModelBinding.read(cartSpec) }
    var pricing: PricingViewModel { viewModelBinding.watch(pricingSpec) }
}
```

- A resolver declaration creates nothing until accessed.
- `read` owns the child without forwarding its state notifications.
- `watch` still forwards child notification → parent notification → refresh
  request for bindings watching the parent. It is not an alias for `read`.
  A root that only reads the parent does not subscribe merely by owning it.
- Use explicit `listen` / `listenState` / `listenStateSelect` for
  business reactions, registered once in `onCreate` or another controlled
  initialization path, never in a computed property.
- Binding-owned `listen` uses `read`: the callback alone does not automatically
  notify the parent. Use `update` / `setState` explicitly when it changes parent
  state. A forwarded broad notification does not synthesize a parent state diff.
- Every parent object generation lazily owns one stable dependency binding. It
  supplies a private child identity, keeps resolved children alive for at least
  the parent's lifetime, and mirrors current root owners in real time.
- Ownership is source-aware. Direct and multiple parent paths sharing one
  visible binding id are released independently.
- One synchronous propagation refreshes each root binding once, after every
  notification has been delivered, so `onUpdate` reads final values even in a
  diamond graph. It runs again only if the `onUpdate` of another binding changes
  something it watches. SwiftUI views are invalidated at once instead, so that
  `withAnimation` works inside a listener, and render with the final values.
  Dependency bindings forward every path without suppressing business
  notifications, so parent listeners may observe intermediate and final derived
  values. Keep business computations in explicit dependency listeners rather than
  binding refresh callbacks.

For example, register a business reaction to a stable child spec:

```swift
@MainActor
final class CartAuditViewModel: ViewModel {
    private(set) var changeCount = 0

    override func onCreate(_ arg: InstanceArg) {
        super.onCreate(arg)
        viewModelBinding.listen(cartSpec) { [weak self] in
            guard let self else { return }
            self.update { self.changeCount += 1 }
        }
    }
}
```

The subscription ends when the parent scope is disposed or unbinds the child.
After an explicit `recycle` of the child, it continues on the replacement as soon
as the parent resolves the child again, for example through a resolver property.
Do not register it again.

## Local scope: sharing one instance across pages

A common case is for page A to display data and page B to edit it. Page A must
see B's changes when B closes; if both pages are alive, A should react to the
changes immediately. Prefer the same spec with an explicit key and default
auto-disposal. Do not set `aliveForever: true` merely to share across pages:

```swift
@MainActor
final class DraftViewModel: ViewModel {
    let documentID: String
    private(set) var title = ""

    init(documentID: String) {
        self.documentID = documentID
        super.init()
    }

    func updateTitle(_ value: String) {
        update { title = value }
    }
}

@MainActor let draftViewModelSpec = ViewModelSpecWithArg<DraftViewModel, String>(
    builder: { DraftViewModel(documentID: $0) },
    key: { "draft-\($0)" }
)

struct PageA: View {
    let documentID: String
    @WatchViewModel private var draft: DraftViewModel

    init(documentID: String) {
        self.documentID = documentID
        _draft = WatchViewModel(draftViewModelSpec(documentID))
    }

    var body: some View {
        VStack {
            Text(draft.title)
            NavigationLink("Edit") { PageB(documentID: documentID) }
        }
    }
}

struct PageB: View {
    @WatchViewModel private var draft: DraftViewModel

    init(documentID: String) {
        _draft = WatchViewModel(draftViewModelSpec(documentID))
    }

    var body: some View {
        TextField(
            "Title",
            text: Binding(
                get: { draft.title },
                set: { draft.updateTitle($0) }
            )
        )
    }
}
```

- A and B resolve the same instance because they use the same resolved
  ViewModel type and key. There is no need to use a cached API to retrieve an
  instance created by the other page.
- Both `watch(spec)` and `read(spec)` bind the instance to the current page. Use
  `watch` when the page must react to VM notifications; use `read` when it only
  invokes methods.
- While A and B both exist, each hosted binding owns the instance. Releasing B
  removes only B's bind, so A keeps the instance alive. When A is also released,
  the final bind is removed and the instance is automatically reclaimed.
- A `key` defines shared identity; it does not retain the instance forever. If
  multiple edit flows can coexist, include a document or session ID in the key
  to prevent unrelated flows from sharing state.
- The resulting lifetime is the union of all participating page scopes. This
  is usually more appropriate than `aliveForever: true`. Use `aliveForever`
  with an explicit key only when the instance must survive with zero bindings.

See `examples/sharing_example.swift` for the complete example.

## Recommended build-time checks

Since 0.12.1, ordinary parameterized specs may omit `key` without a warning.
Use an argument-derived key when separate instances are intended. `aliveForever`
still requires an explicit key. The retired `parameterized-spec-key` entry in
`disabledRules` is accepted as a no-op for compatibility and can be removed.

Recommend enabling `AppleViewModelLint` on each app or business target when
adding or updating AppleViewModel (available since 0.12.0). It combines cycle
checks and three usage checks. The plugin remains opt-in: importing the library
does not enable it. Respect projects that deliberately leave it disabled.

For a SwiftPM consumer, attach the plugin to each target containing ViewModels:

```swift
.target(
    name: "MyFeature",
    dependencies: [
        .product(name: "AppleViewModel", package: "apple_view_model")
    ],
    plugins: [
        .plugin(name: "AppleViewModelLint", package: "apple_view_model")
    ]
)
```

For an Xcode project, add the package and select `AppleViewModelLint` under the
app target's **Build Phases → Run Build Tool Plug-ins**. Build normally to run
checks. Findings are warnings with file/line/column positions; cycle diagnostics
also include the full cycle path and a source note for each dependency edge.
Warnings do not fail builds. Invalid configuration or unreadable inputs do.

| Rule | Respond to a warning |
| --- | --- |
| `dependency-cycle` | Inspect the reported `A -> B -> A` path and each `viewModelBinding.read/watch(spec)` call, including throwing variants; remove unintended mutual ownership. |
| `cached-view-model` | Replace stored/lazy resolved instances with computed resolver properties so later access resolves a new generation after recycle. Local temporaries are allowed. |
| `alive-forever-key` | Give a spec with literal `aliveForever: true` an explicit non-nil key, or use binding-owned lifetime. Constant closures in argument specs are also checked. |
| `unmanaged-construction` | Construct ViewModels inside inline spec builders or recognized `ViewModelFactory.build/buildThrowing` methods; owners resolve the spec through bindings. |

`cached-view-model` and `alive-forever-key` have safe automatic fixes: run
`swift package --allow-writing-to-package-directory apple-view-model-fix`, or the
Xcode command plugin `AppleViewModelLintFix`. A fix is left out unless the sources
show that the behavior stays the same, for example for a property that cleanup code
uses. Review the changes; the warnings that remain need a manual change.

Keep all rules enabled initially. If a project intentionally uses a flagged
pattern, disable only the relevant rule in `.apple-view-model-lint.json` beside
the consumer's `Package.swift` or in the Xcode project directory. For example:

```json
{
  "disabledRules": ["cached-view-model"]
}
```

Use `{"disabledRules": []}` to restore all rules. Edits to an existing config
are tracked automatically; unknown rule IDs fail the scan. Create the file before
the first plugin build. If adding or deleting it later, run `swift package clean`
(or Xcode **Product → Clean Build Folder**) before rebuilding because build systems
can cache the plugin plan's input list. For a project explicitly
requesting cycle checks only, select `AppleViewModelDependencyCheck` instead.
Enable one plugin per target to avoid duplicate cycle diagnostics; the cycle-only
plugin ignores the lint configuration.

Analysis is target-local and syntax-based. Dynamic keys, conditional branches,
overrides, aliases, helpers, generated code, and external modules are not fully
resolved. A warning is a potential type cycle, not proof of a runtime instance
cycle; no warning is not proof of safety. Named helper functions passed as
builders are not followed and their constructor calls may still warn. Keep
runtime cycle checks and lifecycle validation in place. SwiftSyntax is a host-tool
dependency and is not linked into the app, though package resolution may download
it even without plugin activation.

## Lifecycle controls and safety

- Routine cleanup is binding-driven; do not call `vm.dispose()` directly.
- `binding.unbind(vm)` releases one instance's ownership and subscriptions from
  that binding. Other direct and parent sources remain active; a dependency
  binding also releases the root sources propagated by its removed edge.
  A later `watch/read` attaches again; explicit business listeners must be
  registered again.
- `recycle(vm)` is a destructive global escape hatch. It removes every owner
  path and force-disposes the managed object, including `aliveForever`.
- There is no in-place replacement capability. Use a new explicit key for an
  independent instance. If global replacement is intentional, call `recycle`
  and let the SwiftUI wrapper or binding resolver create a new handle and
  dependency tree on the next access. Only binding-owned `listen*` callbacks
  continue on it; do not migrate other relationships.
- After `recycle`, access the SwiftUI wrapper or computed resolver property
  again; a separately stored reference points to the disposed generation.
- Recursive construction, runtime dependency cycles, and invalid nested
  `aliveForever` usage fail fast through `watch/read`, or throw through
  `watchThrowing/readThrowing`. Failed initializers and builders cancel owned
  Tasks, run registered `addDispose` cleanup, and roll back their dependency
  scopes. The failed ViewModel counts as disposed. Other ViewModels that it used
  or created are not affected.
- `ViewModel.reset()` force-disposes all cached generations, including retained
  instances, blocks reentrant resolution during teardown, clears configuration
  and lifecycle observers, and allows initialization again.

Managed ownership is committed before lifecycle/owner callbacks. Dependency
validation and disposal tracking precede the first onBind, permitting reentrant
spec resolution of the registered generation. Cyclic edges are rejected before
bind/unbind side effects. A failed tag batch rolls back only its newly acquired
registrations; pre-existing ownership and reentrant replacements survive.

Lifecycle hooks are `onCreate`, `onBind`, `onUnbind`, and `onDispose`. Register
owned resources with `addDispose` and let the framework invoke cleanup. A block
registered after disposal runs immediately, so late async setup does not leak.
Dependencies can no longer be resolved in it; cleanup that needs one belongs in an
`onDispose(_:)` override, before `super.onDispose(_:)`.

## State and observation

- Choose `ViewModel` for commands/services or broad change events.
- Choose `StateViewModel<State>` for immutable state and state diffs; neither is
  universally preferred.
- `setState` is the only operation that emits a state diff. A plain
  `notifyListeners()` only reaches broad ViewModel listeners.
- Write `listenState` callbacks as `(State, State)` and `listenStateSelect`
  callbacks as `(R, R)`: `previous` is the replaced state or selected value,
  with no extra Optional wrapper. Registration does not emit an initial event.
  Optional `State` or `R` still permits `nil`. The separate `previousState`
  property remains `State?` because it has no value before the first transition.
  Migrate inferred `previous?.field` to `previous.field` for nonoptional states.
- Reentrant `setState` updates `state` immediately, but queues its event until
  the current event reaches all remaining state and general listeners. Treat
  callback arguments as the event snapshot: `vm.state` can already be newer.
  Events drain in FIFO order within one propagation, and disposal discards
  pending events. Root bindings refresh once, after the last event; explicit
  business listeners still receive each transition.
- Full-state equality is local initializer `equals` → global
  `ViewModelConfig.equals` → reference identity for class values; value types
  are treated as changed without a comparator.
- For `Equatable` selected values, comparison order is local selector `equals`
  → global `ViewModelConfig.equals` → Swift equality. Both `listenStateSelect`
  and `StateViewModelSelector` also accept non-`Equatable` selections when the
  caller supplies an explicit typed `equals` closure.
- Prefer the strongly typed `StateViewModelSelector`; keep
  `StateViewModelValueWatcher` only for compatibility with multiple untyped
  selectors. Both rebuild subscriptions when the VM generation changes.
- Pair either selector view with `@ReadViewModel`, not `@WatchViewModel`, to
  avoid a duplicate broad subscription.

## Pause/resume and platform differences

- No pause provider is installed by default.
- Add `AppPauseProvider` for application visibility or
  `UIKitVisibilityPauseProvider` for UIKit page visibility. An app that is only
  inactive, for example under a system alert, keeps updating.
- `pause()` and `resume()` of a `BasePauseProvider` subclass have taken effect
  when they return. `recycle` refreshes a paused binding at once.
- Pause providers can be shared. Removing a provider detaches only that
  binding's subscription, including buffered events from the old subscription.
  Its owner calls `dispose()` when all uses are finished; a disposed provider's
  new streams finish immediately.
- This port currently has no Flutter DevTools extension, `@GenSpec` generator,
  route provider, or ticker provider.
- Swift retains fail-fast `watch/read` for source compatibility and additionally
  exposes throwing builders plus recoverable `watchThrowing/readThrowing`.

## Pitfalls to catch

1. Recommending a keyed `aliveForever` singleton for every service.
2. Caching a resolved ViewModel in `lazy var` or another long-lived field.
3. Assuming `read` is non-binding; it still owns the instance.
4. Using cached lookup as a replacement for a stable spec.
5. Calling `vm.dispose()` instead of relying on binding disposal or explicit
   global `recycle`.
6. Resolving any unkeyed `aliveForever` ViewModel, at root or nested scope.
7. Registering `listen` inside a computed property, or again after `recycle`.
8. Pairing selector observation with a broad `watch` subscription.
9. Calling ViewModel, binding, lifecycle, or registry APIs away from
   `@MainActor`.
10. Assuming `Task {}` created on `@MainActor` is background execution, or
    capturing a ViewModel/binding inside `Task.detached`.
11. Starting ViewModel-owned unstructured work outside `taskScope`, or ignoring
    cooperative cancellation before publishing its result.
12. Creating specs inside SwiftUI `body`; keep specs module-level so identity
    intent and test proxies remain stable.
13. Assuming `watch` does not forward child notifications or refresh bindings.

## Tests and mocks

- Tests must run single-threaded and in XCTest runner order because registry,
  config, lifecycle, reset, and spec-proxy state are process-global. Never use
  `swift test --parallel`, test sharding, or concurrent suites. Use
  `swift test --no-parallel`.
- Put constructor calls inside `ViewModelSpec` builders. Resolve managed
  instances through a test binding instead of constructing them directly.
- Do not retain ViewModels in test fields; use a resolver property backed by the
  binding when a shared fixture is necessary.
- Dispose every test binding.
- `XCTestCase.setUp()` is nonisolated; wrap global reset in
  `MainActor.assumeIsolated`.
- Prefer `overrideWith` (idempotent restore) or async task-local
  `runWithOverride` for mocks. Keep `setProxy` / `clearProxy` only for legacy
  global override compatibility.

```swift
final class MyTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            ViewModel.reset()
        }
    }

    @MainActor
    func test_example() {
        let binding = ViewModelBinding()
        defer { binding.dispose() }

        var value: FeatureViewModel { binding.read(featureSpec) }
        // assertions
        _ = value
    }
}
```

## Verification and dependency installation

```bash
swift build
swift test --no-parallel
```

Platforms: iOS 16+, macOS 13+, tvOS 16+, watchOS 9+, visionOS 1+;
Swift 6.0+. Recommend attaching `AppleViewModelLint` as shown above, then build
the consuming target to verify plugin diagnostics as part of integration.

Before adding or updating the package dependency, query GitHub Releases and use
the newest non-draft, non-prerelease tag. Prefer
`gh release view --repo lwj1994/apple_view_model --json tagName,isDraft,isPrerelease`;
fall back to the Releases page when `gh` is unavailable. Never infer the version
from the default branch, a stale README example, or local tags.

At the time this skill was updated, the latest stable release is `0.14.0`:

```swift
.package(url: "https://github.com/lwj1994/apple_view_model.git", from: "0.14.0")
```
