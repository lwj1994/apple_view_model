# Changelog

All notable changes to AppleViewModel will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/), and this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.14.0] - 2026-12-29

Aligns refresh timing, listeners, construction failures, pausing, and the usage
lint with Flutter `view_model` 1.5.0.

### Changed

Check these when upgrading:

- `onUpdate`, and with it `viewModelBindingDidUpdate()` of a UIKit host, runs once
  after a synchronous propagation has been delivered, not at its first
  notification, so it reads final values. A `UIView.animate` block around a change
  that a listener makes has ended by then; animate in the callback instead.
  SwiftUI views are still invalidated at once, inside `withAnimation`.
- A change made by one binding's `onUpdate` refreshes the others again; a change
  that a binding makes in its own `onUpdate` does not call it again. Bindings that
  keep changing each other's state this way are cut off after about 100 rounds,
  and an error reports the loop.
- Binding-owned `listen`, `listenState`, and `listenStateSelect` continue on the
  replacement after `recycle`, once the same binding resolves that type and key
  again. They used to stop silently. Remove code that registers them again after
  a `recycle`, or each callback runs twice. In a binding that only listens,
  replace it with `read(spec)`, for example in `onUpdate`; nothing else resolves
  the replacement there.
- `addDispose` runs its block immediately when the ViewModel is already disposed.
  It used to drop the block, which leaked resources opened by async setup that
  finished late.
- A ViewModel whose initializer or builder threw counts as disposed. Async work
  that it had started could still resolve dependencies, which nothing released,
  and register cleanup, which nothing ran. Accessing its `viewModelBinding` now
  traps, as it does after disposal; check `isDisposed` or `Task.isCancelled`
  after each `await`.
- `BasePauseProvider.pause()` and `resume()` have taken effect when they return.
  Bindings used to hear about them a moment later. They could still refresh right
  after `pause()`, and showed the old state for a moment after `resume()`.
- `AppPauseProvider` pauses in the background, not as soon as the app is
  inactive. An app under a system alert keeps updating, and one with several
  scenes no longer pauses when only one of them is deactivated.

### Fixed

- An initializer that throws no longer affects another ViewModel that it used. A
  shared one could not resolve its dependencies afterwards, and a global one of
  another type that was created meanwhile lost its `addDispose` blocks and its
  Tasks.
- When an initializer or builder throws, `addDispose` blocks run before the
  dependencies are released, as they do on disposal, and `[weak self]` in them
  still finds the ViewModel. Both used to be gone by then. A ViewModel that listens
  to itself no longer leaks when this happens.
- A builder can release the last other instance of its type. Resolving used to
  fail with an error about a disposed Store.
- An initializer can change a ViewModel that a binding watches, and a recycled
  ViewModel can notify in `onUnbind`. The `onUpdate` of that binding used to run
  too early, and trapped if it resolved the ViewModel in question. It now runs
  afterwards. If it recycles the new ViewModel, the call that resolves it returns
  the replacement.
- A closed page no longer stays an owner of a ViewModel that it did not resolve
  itself. That happened when the initializer of its own ViewModel was the first to
  use a dependency of a global ViewModel of another type, or of an `aliveForever`
  one without owners.
- `watchCachesByTag` and `readCachesByTag` fail if a lifecycle hook of one result
  releases another. They used to return an instance that could be disposed.
- Recycling a ViewModel, or closing the bindings that own it one by one, no longer
  takes quadratic time. With thousands of owners, such as list cells, it blocked
  the main thread for seconds in debug builds.
- A notification no longer takes longer the more ViewModels are alive.
- A `ViewModelLifecycle` observer that is removed while an event is delivered no
  longer receives it. The closure that `addLifecycle` returns removes only its own
  registration of an observer that was added twice.
- `hasListeners` is also true for a `StateViewModel` that has only state
  listeners, such as those of `listenState` and `StateViewModelSelector`.
- An object that a builder returns for two keys is disposed only once.
- The default log and the `localizedDescription` of a `ViewModelError` contain the
  message. They used to show only a generic text such as "The operation couldn't
  be completed".
- `cached-view-model` also reports a resolution inside `?:`, `??`, an `if` or
  `switch` expression, a cast, or a closure that runs at once; an assignment
  through `self?.child`; and the result of a single cached lookup, such as
  `readCached`. It no longer takes a local variable that `if var`, `for`, or
  `case` declares for the property of the same name.
- `unmanaged-construction` accepts a builder that `?:`, `if`, or `switch` chooses,
  the builder of a custom factory or of a function that returns a spec, a builder
  that is the default of a parameter or that a factory stores, and a `build` method
  in an extension of a protocol that refines `ViewModelFactory`.
- The `alive-forever-key` fix no longer makes specs share an instance by accident.
  It avoids every key that the sources already have, and there is no fix for a
  spec that uses its scope, such as a parameter or a generic type, or for
  arguments that a key cannot tell apart.
- The `cached-view-model` fix is no longer offered where a computed property might
  not do the same: an access could resolve another instance, as with
  `itemSpec(UUID())` or an argument that changes, something sets the property or
  can use it after disposal, a property wrapper needs its storage, or the type has
  another meaning there. A property that is not `lazy`, static, or global gets its
  value together with its object, so there is no fix for it either. With `--target`,
  the rest of the package counts as well.
- Fixes no longer break the build of a spec with a `tag` or of a `private(set)`
  property, keep comments and line endings, and run until none is left. A file
  that belongs to several targets is fixed and reported once, and a symbolic link
  to a source stays a link.

### Added

- Debug builds with logging enabled warn when an unkeyed spec is called with
  another plain value than the one its cached instance was built from.

## [0.13.1] - 2026-11-19

### Fixed

- Fix a main-thread hang when many bindings own the same ViewModel that has
  dependencies, for example every cell of a long list reading one shared
  ViewModel. Each owner change used to resynchronize every dependency against
  the full owner list (quadratic in the owner count, repeated per dependency
  level) and to scan every owner for the primary owner, so binding or releasing
  thousands of cells could block the main thread for minutes in debug builds.
  Dependency bindings now apply the single added or removed owner
  incrementally with identity-keyed lookups, falling back to a full resync only
  when a change was skipped by reentrancy or all owners were cleared at once.
  Owner snapshots and primary-owner ids are computed only for diagnostics
  listeners. Ownership semantics and lifecycle order are unchanged (aligned
  with Flutter `view_model` 1.3.4).

## [0.13.0] - 2026-10-28

### Added

- `AppleViewModelLintFix` command plugin (`swift package apple-view-model-fix`)
  and a scanner `--fix` mode apply safe fixes: a stored or `lazy` resolved
  property becomes a computed property, and an `aliveForever` spec gets a key
  named after its variable.

### Fixed

- `NSObject.viewModelBinding` installs a fresh binding when the previous one was
  disposed ahead of the host, instead of handing out a disposed binding whose
  next resolution traps.
- Document the refresh contract of `ViewModelBinding.onUpdate` and
  `ViewModelBindingRefreshable` (a coalesced request whose read must be
  deferred), and the cooperative-cancellation caveat for `viewModelBinding`
  access after `await` in `taskScope` Tasks.

## [0.12.2] - 2026-10-16

### Fixed

- Recognize local variables in implicit computed-property and subscript getters,
  preventing false `cached-view-model` warnings for locally resolved ViewModels.
- Resolve getter-local bindings and specs within their lexical scopes while
  preserving warnings for stored/lazy ViewModel caches and dependency cycles.

## [0.12.1] - 2026-10-15

### Removed

- Remove the `parameterized-spec-key` warning. Ordinary argument specs may omit
  a key; the `alive-forever-key` check still requires an explicit key for retained
  specs. Keep the remaining usage checks and dependency-cycle diagnostics.
- Accept the retired rule in `disabledRules` as a no-op so existing configuration
  continues to build. Update the English guide and recommended skill usage.

## [0.12.0] - 2026-10-15

### Added

- Optional `AppleViewModelLint` plugin, sharing the dependency scanner and
  adding warnings for cached resolved ViewModels, literal unkeyed
  `aliveForever`, construction outside recognized builders/factories, and
  parameterized specs without keys. Supports per-rule disabling through
  `.apple-view-model-lint.json`; the cycle-only plugin retains its behavior.
  Configuration edits are incremental; adding/removing the optional config
  requires a clean build to refresh cached plugin input lists.
- Optional `AppleViewModelDependencyCheck` build tool plugin for SwiftPM and
  Xcode targets. Warns about potential ViewModel type dependency cycles with
  deterministic cycle paths and file/line/column locations for each edge.
  Uses SwiftSyntax in a separate host tool, leaves runtime cycle detection
  unchanged, and does not fail builds for detected cycles.
- Serial scanner regression tests and downstream plugin integration checks for
  opt-in behavior, source changes, configuration changes, and warning locations.
- Support SwiftSyntax 600.0.1 through 604.x for the host scanner, allowing
  consumers to share a compatible version with other tooling dependencies.

### Changed

- Recommend `AppleViewModelLint` for app and business targets in the README and
  bundled skill, with SwiftPM/Xcode setup, rule guidance, configuration examples,
  and analysis limits. Runtime cycle detection and lifecycle APIs are unchanged.

## [0.11.1] - 2026-10-14

### Changed

- Centralize managed ownership changes in the handle. Both handle sources and
  ViewModel owner records are committed before lifecycle/owner callbacks run;
  owner ordering is derived from the source ledger. Public resolution and
  lifecycle APIs remain unchanged.
- Validate dependency edges and install cache/disposal tracking before binding,
  allowing reentrant reads and watches from onBind to reuse the same generation.
- Remove unreachable error wrappers around non-throwing lifecycle and disposal
  callbacks; genuinely throwing listeners and factory errors retain their handling.

### Fixed

- 子依赖回调重绑 parent 时取消过期 `onUnbind`；重绑后再次解绑只派发本次释放的通知。
  回调提前 recycle、reset 或释放最后一个 owner 时，在销毁前补齐最终 `onUnbind`。
- Fall back from a key to a tag only when the key is unavailable. Propagate ownership
  attachment errors instead of silently resolving a different tagged instance.
- Retain and dispose the lifecycle observer cancellation callback in the test
  suite for compatibility with Swift compilers that reject unused functions.
- Reject cyclic dependencies before ownership callbacks and prevent older owner
  snapshots from being delivered after a reentrant ownership change.
- Give each dependency attachment and controller registration its own identity,
  so old cleanup cannot remove a replacement installed by reentrant resolution.
  Preserve Apple's propagated-root-before-dependency unbind order and silent
  explicit unbind behavior.
- Preflight tag batches and roll back only registrations acquired by a failed
  batch, preserving prior ownership and reentrant replacement subscriptions.
- Reclaim unowned tentative generations after failed attachment, including
  aliveForever instances, while retaining generations claimed by another owner.
  Evict recycled parents before publishing propagated owner removals.

### Added

- Codecov coverage reporting for serial macOS tests in CI, with a reusable LCOV
  export script, 100% source line coverage checks, and a README badge.
- Tests for parameterized spec builders and overrides, registry and ownership
  edge cases, mounted SwiftUI wrappers/selectors, and fail-fast contracts in
  serial subprocesses with crash-safe coverage profiling.
- Ownership commit regression tests covering callback consistency, reentrant
  resolution/disposal, cycle rejection, stale notifications, batch rollback,
  dependency reattachment, and shared-generation survival.

## [0.11.0] - 2026-10-10

Aligns the resolution-cache, cached-query, and listener contracts with
[Flutter `view_model` PR #82](https://github.com/lwj1994/flutter_view_model/pull/82)
at commit [`c49171884eaa82b15888104ba7283f9bd422435b`](https://github.com/lwj1994/flutter_view_model/commit/c49171884eaa82b15888104ba7283f9bd422435b).
Also reviews the existing core lifecycle, ownership, selector, and pause
contracts against that same Flutter revision.

### Changed

- Cache resolved handles per binding by ViewModel type and effective key.
  Repeated `watch(spec)` / `read(spec)` calls reuse a handle already owned
  directly by that binding without repeating registry resolution or ownership
  registration. Direct ownership checks, `aliveForever` key validation, and
  read-to-watch subscription upgrades remain in place.
  Unbind, recycle, handle disposal, binding disposal, and reset invalidate the
  relevant entries.
- Find the newest cached instance with one O(n) scan of creation indices.
  Unkeyed, untagged single-result cached queries remain supported without a
  deprecation warning. Reading an older instance does not change creation
  order; creation and recycling can change the next query result.
- **Source-breaking:** `listenState` callbacks now receive
  `(State, State) throws -> Void`, and `listenStateSelect` callbacks receive
  `(R, R) throws -> Void`, including binding helpers. A callback represents an
  actual transition, so `previous` has no extra Optional wrapper. Update
  callback type annotations and Swift-inferred expressions such as
  `previous?.count` to `previous.count` when the state is non-optional. Optional
  state/selection types can still contain `nil`; the separate `previousState`
  property remains `State?`.
- Document that specs, builders, and constructor arguments do not participate
  in instance identity. Keep stable specs plus `watch` / `read` as the primary
  resolution APIs and cached queries as advanced lookup-only APIs.

### Added

- Public `ViewModelBinding.unbind(_:)` for releasing one instance's direct
  ownership and subscriptions while preserving other owners. Dependency
  bindings also remove the root sources propagated by the released edge.
- Custom-equality overloads for `listenStateSelect` and
  `StateViewModelSelector` that accept selected values without `Equatable`
  conformance. Existing `Equatable` APIs retain their local → global → default
  comparison policy.
- An iOS Simulator build in CI to compile UIKit integration alongside the
  macOS build and serial tests.
- Debug ambiguity warnings for single-result tag queries matching multiple
  cached instances. Results still use tag equality and return the newest
  matching instance. Warnings are deduplicated per ViewModel type using object
  identity for class-backed tags and equality for Swift value tags, without
  calling the tag's hash function for warning bookkeeping. Warnings respect
  `ViewModel.config.isLoggingEnabled`. Reset clears the warning history;
  untagged, exact-key, and tag-batch lookups do not warn.

### Fixed

- Run `addDispose` callbacks and cancel owned Tasks when a ViewModel initializer
  or builder throws before a handle takes ownership. Successful construction
  leaves cleanup registered for normal disposal, and rollback remains idempotent.
- Reserve creation indices before lifecycle callbacks can create another
  instance of the same type, keeping newest/tag queries ordered during nested
  `onCreate` and `onBind` resolution.
- Ignore pause events from cancelled or removed provider subscriptions,
  including removal followed by re-adding the same provider. New subscriptions
  to disposed providers now finish immediately.
- Release application notification observers when an `AppPauseProvider` is
  deinitialized, without disposing providers shared by other bindings.
- Use constant-time listener membership checks during notification dispatch,
  preserving registration order, independent cancellation, and error isolation.
- Release consumed state events during long reentrant cascades using an
  amortized O(1) FIFO queue, so earlier state objects are not retained until
  the entire cascade ends.
- Deliver reentrant `setState` events in FIFO order. State changes immediately,
  but every remaining listener receives the current transition before a
  listener-triggered transition is dispatched. Each event keeps its original
  previous/current values, and the synchronous dispatch uses one update
  transaction to coalesce root refresh requests. Disposing a ViewModel stops
  delivery and clears pending transitions.
- Forward every dependency notification while coalescing only root refreshes.
  This keeps parent business listeners from losing queued child transitions.
  In a watched diamond, both dependency paths reach business listeners and
  the root host still refreshes once, matching the Flutter contract.

## [0.10.0] - 2026-09-11

### Added

- Add `sequential: true` to `taskScope.io` for ordered execution within one
  `ViewModelTaskScope`. Only sequential IO tasks join the sequence; ordinary
  IO tasks, main-actor Tasks, and independent scopes remain concurrent.
- Reset the sequential IO tail in `cancelAll()` so fresh work does not wait
  for previously cancelled tasks. Existing tasks still cancel cooperatively.
- Add tests using explicit async gates for scope independence, default
  concurrency, mixed sequential/concurrent calls, and sequence reuse after
  cancellation, plus coverage for predecessor failures and cancellation.

## [0.9.0] - 2026-09-11

### Changed

- Rename `taskScope.detachedTask` to `taskScope.io` (source-breaking), retaining
  the `Task.detached` implementation and throwing/nonthrowing async overloads.
- Default both `taskScope.io` overloads to `.userInitiated` (equivalent to `.high`),
  while preserving explicit priority overrides. Prefer this helper for background
  computation and nonisolated async work in documentation.
- Clarify SwiftUI wrapper usage and computed binding resolvers in README and
  skill examples.

### Added

- Add tests for background execution, default priority, error propagation,
  and cooperative cancellation of running `taskScope.io` work on ViewModel disposal.

## [0.8.0] - 2026-09-09

### Changed

- Clarify dependency notification forwarding and business listeners: a parent's
  `watch(childSpec)` still forwards child notifications through
  `parent.notifyListeners()`, while `read` does not forward ordinary changes.
  Register custom business logic with `listen`, `listenState`, or `listenStateSelect`.

### Fixed

- Fix false equality in the default state comparison caused by bridging value
  types to `AnyObject`; reference identity is now checked only for class instances.
- Mark handles unavailable before disposal callbacks run to prevent reentrant
  recycling, duplicate disposal, and rebinding to instances being disposed.
  Ordinary unbind callbacks can still keep an instance alive by adding a new owner.
- Skip disposing handles in cached lookups so lifecycle callbacks cannot retrieve
  unavailable instances.
- Break the retain cycle in the Store cleanup closure so stores can be released
  after removal from the registry.

### Removed

- **Breaking change:** Remove the overridable `ViewModel.onDependencyNotify(_:)`
  hook. Move business logic from existing overrides to `listen*` callbacks
  registered during initialization. Internal dependency notification forwarding
  remains in place; `listen*` callbacks do not implicitly notify the parent.

## [0.7.2] - 2026-09-03

### Fixed

- Restore Swift 6.0 and 6.1 compiler compatibility by replacing the
  Swift 6.2-only `isolated deinit` syntax in `ViewModelTaskScope` while
  preserving its final Task cancellation fallback.

## [0.7.1] - 2026-09-03

### Fixed

- Keep `AppPauseProvider` available on watchOS by observing WatchKit app
  lifecycle notifications instead of the unavailable `UIScene` notifications.

## [0.7.0] - 2026-08-28

### Added

- Add the lazy `ViewModel.taskScope`, with `task(...)` and
  `detachedTask(...)` helpers for unstructured Tasks owned by a managed
  ViewModel generation. Completed Tasks unregister automatically; normal
  disposal, explicit `recycle`, and `ViewModel.reset()` cancel active Tasks.
  `cancelAll()` supports data-source rebinding without disposing the ViewModel.

### Changed

- Document why AppleViewModel keeps lifecycle and state on `@MainActor`, and
  how to isolate CPU-heavy work before applying its result on the main actor.

### Fixed

- Exclude the `UIViewController` documentation extension from watchOS builds,
  where UIKit is importable but `UIViewController` is unavailable.

## [0.6.0] - 2026-08-02

### Added

- Add an English, skill-local Instagram architecture example showing a
  multi-root SwiftUI app composed from API, repository, user, feed,
  post-detail, comment, and startup-coordinator ViewModels.
- Add nested/idempotent `overrideWith` and task-local async
  `runWithOverride` for base and parameterized specs.
- Add `throwingBuilder` plus recoverable `watchThrowing` / `readThrowing`
  resolution alongside the source-compatible fail-fast `watch` / `read` APIs.
- Add the strongly typed SwiftUI `StateViewModelSelector` with optional local
  equality.

### Changed

- `ViewModel.reset()` now force-disposes every cached generation, including
  `aliveForever`, rejects reentrant creation, clears configuration/lifecycle
  state only after teardown, and permits re-initialization.
- Listener and state-listener dispatch uses ordered token snapshots, isolates
  throwing callbacks, preserves frozen diffs across reentrant updates, and
  applies selector equality as local → global → `Equatable`.
- SwiftUI ViewModel/cached hosts re-resolve after recycle, and state selector
  hosts rebuild subscriptions when the VM generation changes.
- Existing non-throwing `maybe*Cached` APIs remain source-compatible; new
  `maybe*CachedThrowing` counterparts return `nil` for `ViewModelError` while
  preserving unexpected errors. A throwing global error handler is itself
  caught and logged.

### Fixed

- Keep SwiftUI watch/read and cached hosts aligned with the latest factory,
  key, tag, selector, and equality inputs while correctly following recycled
  ViewModel generations.
- Roll back provisional owner and dependency attachments when construction,
  lifecycle reentrancy, or cycle validation aborts resolution, including newly
  created `aliveForever` generations.

### Removed

- Remove `ObservableValue`, `ObservableStateViewModel`, and SwiftUI
  `ObserverBuilder` APIs to match Flutter `view_model` 1.1.0.

## [0.5.0] - 2026-07-27

### Removed

- Remove the public `ViewModelBinding.recreate(_:builder:)` API together with
  Manager, Store, and `InstanceHandle` in-place replacement logic, plus all
  `InstanceAction` / `currentAction` bookkeeping.
- Remove the SwiftUI `ViewModelBuilder` convenience view. Use
  `@WatchViewModel(spec)` for reactive spec-based resolution.

### Changed

- AutoDispose now observes handle disposal only. Owner paths, ViewModel
  listeners, binding-owned subscriptions, and dependency edges are no longer
  migrated between object generations.
- Obtain a distinct instance with a new explicit key, or globally `recycle` the
  old generation and let a resolver property call `watch/read(spec)` again.

## [0.4.2] - 2026-07-27

### Documentation

- Make stable `ViewModelSpec` plus `watch/read` the unambiguous default in the
  README, bundled skill, project guidance, examples, and public API comments.
- Separate cached lookup into an advanced-only section and document its cache
  miss, creation-order, identity, and cross-owner lifecycle coupling.
- Replace the UIKit `lazy var` example with a computed resolver property and
  make the sample counter binding-managed by default.

## [0.4.1] - 2026-07-27

### Fixed

- Require an explicit key for every `aliveForever` spec, including root
  bindings as well as ViewModel-to-ViewModel dependencies. Invalid
  configurations now fail fast before the builder runs, while the Store
  enforces the same rule for internal factories.

### Tests

- Add root, computed-key, and Store-boundary validation coverage while
  retaining serial execution with `swift test --no-parallel`.

## [0.4.0] - 2026-07-27

Aligns AppleViewModel's module-composition, dependency ownership, and instance
identity semantics with Flutter `view_model`.

### Changed

- VM-to-VM dependencies now resolve through a stable binding owned by each parent object generation. Unkeyed children retain identity while shared-parent root owners join or leave, and child lifetime cannot be shorter than the parent generation that owns it.
- Unkeyed specs now reuse one instance per resolved ViewModel type within a binding; different bindings remain isolated. Use explicit keys for cross-binding sharing or multiple same-type instances in one binding.
- Owner tracking is source-aware, so direct and parent-propagated paths with the same visible binding id can be released independently.
- Synchronous dependency propagation is transaction-based and updates each binding at most once in diamond graphs.
- `recycle(_:)` now finds and disposes the managed instance globally, including children owned only through a parent. Added `recreate(_:builder:)` to replace an object while preserving active owners.
- Align README, project guidance, and the bundled skill with Flutter `view_model` terminology: spec-first resolution, managed non-singleton modules by default, resolver properties, advanced cached lookup, and source-aware lifecycle controls.

### Safety

- Nested `aliveForever` dependencies must use an explicit key.
- Construction/recreation uses checked transactions; reset-invalidated replacements are disposed instead of being installed into a dead handle.

### Tests

- Add shared-parent handoff, multi-path ownership, global child recycle, watch/read bubbling, diamond de-duplication, recreation, retained-parent, and reset-during-recreate coverage.
- Require the suite to run serially with `swift test --no-parallel` because registry, configuration, lifecycle, and proxy state are process-global.

## [0.3.3] - 2026-05-11

### Changed

- **`viewModelBinding` resolution no longer uses `@TaskLocal`.** The previous mechanism wrapped construction in `ViewModelBinding.$current.withValue(self)` and relied on `@TaskLocal` propagation to surface the binding inside `init()` / `onCreate(_:)`. That made `viewModelBinding` access from `Task.detached`, old Combine sinks, UIKit target/action callbacks, and any other non-Task-inheriting context fragile during the construction window. The new mechanism:
  - injects the parent binding into the VM's `refHandler` via `addRef(...)` *inside* the builder closure, immediately after `factory.build()` returns and *before* `InstanceHandle.init` invokes `onCreate(_:)`. From `onCreate` onward `viewModelBinding` reads from `dependencyBindings` and is no longer sensitive to execution context;
  - replaces `@TaskLocal current` with a `@MainActor`-local stack pushed by `ViewModelBinding.withBuilding(_:_:)` for the duration of `factory.build()`. This is the only fallback path now, used solely while the VM's `init()` body is running.

### Removed

- **Breaking:** `ViewModelBinding.current` (the `@TaskLocal`) and the `_currentTaskLocal` SPI hook have been removed. Direct callers should migrate to `ViewModelBinding.currentBuilding` (SPI), but in practice no application code should be reading this — the binding is reachable through `viewModelBinding` from any point past the VM's `init()`.

### Tests

- Replace the TaskLocal-mechanism white-box test in `OnCreateBindingResolutionTests` with two cases: one that asserts `viewModelBinding` resolves correctly inside `onCreate`, and a new `Task.detached` regression that confirms a detached task spawned from `onCreate` still reaches the parent binding (the headline win of the new mechanism — TaskLocal would have lost the binding across the detach boundary).

## [0.3.2] - 2026-05-07

### Fixed

- **`ViewModel.onCreate(_:)` could not access `viewModelBinding`.** `InstanceHandle.init` invokes `onCreate` synchronously after the builder returns but before `AutoDisposeInstanceController` injects the parent binding via `refHandler.addRef(...)`. Previously the `ViewModelBinding.$current` TaskLocal scope only wrapped `factory.build()`, so by the time `onCreate` ran neither `dependencyBindings` nor the TaskLocal was available — any `viewModelBinding.read(...)` / `viewModelBinding.watch(...)` call in `onCreate` trapped with "No binding available". The fix moves the `withValue(self)` scope to wrap the entire `instanceController.getInstance(...)` call in `ViewModelBinding.createViewModel`, so dependency resolution from inside `onCreate` now works the same way it does from `init()`.

### Tests

- Add `OnCreateBindingResolutionTests` (8 cases) covering: `read` / `watch` from `onCreate`, TaskLocal mechanism verification, `init`/`onCreate` resolution parity, parent-dispose cascade, nested `onCreate` dependency chains, shared cached instance fires `onCreate` once, and registry visibility from sibling bindings.

## [0.3.1] - 2026-04-29

### Added

- Add SPDX license identifier (`Apache-2.0`) and copyright notice to `Package.swift` and module entry point.
- Add Swift Package Index (SPI) and release version badges to README.

### Changed

- Rename skills directory from `apple_view_model` to `apple-view-model`.

## [0.3.0] - 2026-04-29

Ships a listener-cleanup fix for `StateViewModelValueWatcher` and renames an internal parameter for clarity. Pure quality release — no API surface changes beyond the platform floor.

### Changed

- **`listen` → `observeRecreate`** parameter rename in `getInstancesByTag` (internal API). Call sites in `ViewModelBinding.watchCachesByTag` / `readCachesByTag` updated.

### Fixed

- **`StateViewModelValueWatcher`** now properly unregisters listener disposers in `deinit`. Previously, Swift 6's non-isolated `deinit` blocked access to `@MainActor` stored disposer closures, leaving orphaned listeners attached to the backing `StateViewModel` until it was itself disposed. Now uses `nonisolated(unsafe)` storage + a `Task { @MainActor }` cleanup in `deinit` so listeners are detached promptly.

### Notes

- The `OSAllocatedUnfairLock` is declared `nonisolated(unsafe) var` — the Swift 6 compiler flags mutable global state, but the lock itself is the synchronization mechanism. This is the same pattern recommended by the concurrency diagnostics ("disable concurrency-safety checks if accesses are protected by an external synchronization mechanism").
- Consumers pinning `from: "0.2.0"` in their `Package.swift` are unaffected; only callers with an explicit `.upToNextMinor(from: "0.2.0")` that also target sub-iOS-16 will see the version resolve to 0.3.0.

## [0.2.0] - 2026-04-19

Folds `ObservableViewModel` into the base `ViewModel` class. Every VM is now a first-class SwiftUI citizen — drop any `ViewModel` subclass into `@StateObject` or `@ObservedObject` without choosing a special base class.

### Changed

- **`ViewModel` now conforms to `ObservableObject`** directly. `notifyListeners()` automatically fires `objectWillChange.send()` so all VMs drive SwiftUI view updates out of the box.

### Removed

- **Breaking**: `ObservableViewModel` (and its deprecated alias `ChangeNotifierViewModel`) removed. Migration: replace `: ObservableViewModel` with `: ViewModel` — the base class now includes the `ObservableObject` conformance that `ObservableViewModel` previously provided.

## [0.1.0] - 2026-04-18

Initial release. Ported from the Flutter package [`view_model`](https://github.com/lwj1994/flutter_view_model).

### Added — Core

- **`ViewModel`** — base class with `listen` / `notifyListeners` / `update` / `addDispose` and lifecycle hooks (`onCreate`, `onBind`, `onUnbind`, `onDispose`).
- **`StateViewModel<State>`** — immutable state management via `setState` / `listenState` / `listenStateSelect`. Equality resolution: instance-level `equals` → global `config.equals` → reference identity.

### Added — Spec / Factory

- **`ViewModelSpec<T>`** — zero-argument factory declaration.
- **`ViewModelSpecWithArg1..4`** — 1–4 argument factories using `callAsFunction`.
- **`key` / `tag` / `aliveForever`** controls for sharing and lifecycle.
- **`setProxy` / `clearProxy`** for swapping builders in tests.

### Added — Registry

- **`InstanceManager` / `Store<T>` / `InstanceHandle` / `InstanceFactory`** — instance registry keyed by `ObjectIdentifier(T.self)` and `key`, with `bindingIds` reference counting.

### Added — Binding

- **`ViewModelBinding` + `HostedViewModelBinding`** — DI container supporting `watch` / `read` / `watchCached` / `readCached` / `maybeWatchCached` / `maybeReadCached`.
- **`ViewModelBindingHandler`** — internal dependency resolver (SPI-hidden).
- **`@TaskLocal static var current: ViewModelBinding?`** — Swift equivalent of Dart's Zone for VM-to-VM dependency injection. A VM's `viewModelBinding` property resolves to the binding that created it, enabling fully decoupled cross-module DI.

### Added — Pause / Resume

- **`PauseAwareController` + `BasePauseProvider`** — driven by `AsyncStream<Bool>`.
- **`AppPauseProvider`** — subscribes to `UIScene.willDeactivateNotification` / `didActivateNotification`.
- **`UIKitVisibilityPauseProvider`** — manual pause/resume for UIKit view/controller visibility.

### Added — SwiftUI

- **`@WatchViewModel(spec)` / `@ReadViewModel(spec)`** property wrappers.
- **`ViewModelBuilder(spec) { vm in … }` / `CachedViewModelBuilder`**.
- **`ObserverBuilder(value) { … }`** — convenience binding for `ObservableValue`.
- **`StateViewModelValueWatcher`** — fine-grained rebuild via `listenStateSelect`.

### Added — UIKit / NSObject

- **`NSObject.viewModelBinding`** — associated-object-backed `HostedViewModelBinding` that auto-disposes when the host is deallocated.
- **`ViewModelBindingRefreshable`** protocol — implement `viewModelBindingDidUpdate()` to receive refresh notifications.

### Added — Observable

- **`ObservableValue<T>` + `ObservableStateViewModel<T>`** — lightweight subscribable values backed by `StateViewModel` + `shareKey`. Two `ObservableValue` instances with the same `shareKey` read and write the same underlying state.

### Added — Configuration

- **`ViewModelConfig`** — `isLoggingEnabled` / global `equals` / global `onError`.
- **`ViewModelLifecycle`** — process-level lifecycle observer.
- **`ViewModel.initialize(config:lifecycles:)`** / `ViewModel.addLifecycle(_:)`.

### Added — Logging

- Built on `os.Logger` (`subsystem: "tech.echoing.AppleViewModel"`).
- `viewModelLog` / `reportViewModelError` are `nonisolated` — safe to call from any actor, background `Task`, or `@Sendable` callback.

### Tests

- 43 unit tests covering core VM, StateVM, binding watch/read, spec sharing, parameterized specs, dependency injection, lifecycle, pause/resume, ObservableValue, and NSObject binding.

### Platforms

- iOS 16+ / macOS 13+ / tvOS 16+ / watchOS 9+ / visionOS 1+.
- Swift 6.0+ with full language mode and strict concurrency. All public API is `@MainActor`.
