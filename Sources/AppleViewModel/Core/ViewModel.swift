import Foundation
import Combine

/// Base class for business ViewModels, equivalent to the Dart `mixin ViewModel`.
///
/// Swift has no mixins, so subclassing takes the place of `with ViewModel`.
/// Any subclass automatically gains:
/// - listener registration and fan-out (`listen`, `notifyListeners`, `update`),
/// - lifecycle hooks (`onCreate`, `onBind`, `onUnbind`, `onDispose`),
/// - cleanup registration (`addDispose`),
/// - a stable generation-owned `viewModelBinding` for resolving child modules.
///
/// Every `ViewModel` is also a SwiftUI `ObservableObject`: `notifyListeners()`
/// emits `objectWillChange` before fanning out to the internal listener list,
/// so instances can be handed directly to `@StateObject` / `@ObservedObject`.
///
/// Instances should normally be resolved by a `ViewModelBinding` from a stable
/// `ViewModelSpec`. Static cache lookup is an advanced escape hatch for querying
/// an instance already created by another owner.
@MainActor
open class ViewModel: InstanceLifeCycle, ObservableObject {
    // MARK: - Global configuration

    private static var _lifecycles = ListenerList<any ViewModelLifecycle>()
    private static var _initialized = false
    private static var _isResetting = false

    /// Snapshot of the global configuration.
    ///
    /// Backed by a lock-protected container, so this accessor is safe from any
    /// isolation domain — including background `Task`s and `@Sendable` callbacks.
    /// This is what lets `viewModelLog` / `reportViewModelError` escape `@MainActor`.
    public nonisolated static var config: ViewModelConfig {
        ViewModelGlobalConfig.current
    }

    /// Install the global configuration once per process. Subsequent calls are ignored.
    ///
    /// - Parameters:
    ///   - config: Custom configuration. Optional.
    ///   - lifecycles: Observers that receive create/bind/unbind/dispose events for every
    ///     ViewModel in the process.
    public static func initialize(
        config: ViewModelConfig = ViewModelConfig(),
        lifecycles: [any ViewModelLifecycle] = []
    ) {
        if _initialized || _isResetting { return }
        _initialized = true
        ViewModelGlobalConfig.set(config)
        for lifecycle in lifecycles { addLifecycle(lifecycle) }
    }

    /// Add a global lifecycle observer. Returns a closure that removes this
    /// registration; calling it again has no effect.
    ///
    /// An observer can add or remove observers while it is called. One added then
    /// hears only later events, and one removed then hears nothing more.
    @discardableResult
    public static func addLifecycle(_ lifecycle: any ViewModelLifecycle) -> () -> Void {
        let token = _lifecycles.add(lifecycle)
        return { _lifecycles.remove(token) }
    }

    /// Removes every registration of `lifecycle`.
    public static func removeLifecycle(_ lifecycle: any ViewModelLifecycle) {
        for token in _lifecycles.tokens where _lifecycles[token] === lifecycle {
            _lifecycles.remove(token)
        }
    }

    private static func notifyLifecycles(_ notify: (any ViewModelLifecycle) -> Void) {
        for token in _lifecycles.tokens {
            if let lifecycle = _lifecycles[token] { notify(lifecycle) }
        }
    }

    /// Completely resets the ViewModel runtime for test/process isolation.
    ///
    /// Every cached generation is force-disposed, including `aliveForever`
    /// entries. Configuration and lifecycle observers are cleared, and the
    /// runtime may be initialized again afterward.
    public static func reset() {
        // Cover the whole reset, not only registry disposal. A nested reset
        // triggered by one instance's teardown must not clear configuration or
        // lifecycle observers while the outer reset is still disposing peers.
        guard !_isResetting else { return }
        _isResetting = true
        defer { _isResetting = false }

        InstanceManager.shared.debugReset()
        _initialized = false
        ViewModelGlobalConfig.reset()
        _lifecycles.removeAll()
    }

    @available(*, deprecated, renamed: "reset")
    public static func debugReset() {
        reset()
    }

    // MARK: - Static cache lookup

    /// Advanced lookup-only API. Fetch an already-created ViewModel by key or
    /// tag. Throws `ViewModelError` when no match is found or when the match has
    /// already been disposed. Prefer `ViewModelBinding.read(_:)` with a stable
    /// spec for normal dependency resolution.
    /// With neither key nor tag, returns the newest cached instance of `T` by
    /// creation order, unchanged by reads. A tag filters that same ordering;
    /// multiple matches emit a DEBUG diagnostic when logging is enabled.
    public static func readCached<T: ViewModel>(
        key: AnyHashable? = nil,
        tag: AnyHashable? = nil
    ) throws -> T {
        var found: T?
        if let key {
            do {
                found = try InstanceManager.shared.get(
                    T.self,
                    factory: InstanceFactory(arg: InstanceArg(key: key))
                )
            } catch is ViewModelError {
                if tag == nil {
                    throw ViewModelError("no \(T.self) instance found")
                }
                // Expected key miss: fall through to the optional tag lookup.
            }
        }
        let vm: T
        if let found {
            vm = found
        } else {
            vm = try InstanceManager.shared.get(
                T.self,
                factory: InstanceFactory(arg: InstanceArg(tag: tag))
            )
        }
        if vm.isDisposed {
            throw ViewModelError("\(T.self) is disposed")
        }
        return vm
    }

    /// Advanced lookup-only API. Same as `readCached` but returns `nil` on a
    /// lookup failure. Prefer spec-based resolution in normal code.
    public static func maybeReadCached<T: ViewModel>(
        key: AnyHashable? = nil,
        tag: AnyHashable? = nil
    ) -> T? {
        try? maybeReadCachedThrowing(key: key, tag: tag)
    }

    /// Recoverable counterpart of `maybeReadCached` that preserves unexpected
    /// non-ViewModel errors while returning `nil` for framework lookup errors.
    public static func maybeReadCachedThrowing<T: ViewModel>(
        key: AnyHashable? = nil,
        tag: AnyHashable? = nil
    ) throws -> T? {
        do {
            return try readCached(key: key, tag: tag)
        } catch is ViewModelError {
            return nil
        }
    }

    // MARK: - Per-instance state

    public internal(set) var instanceArg: InstanceArg = InstanceArg()

    public var tag: AnyHashable? { instanceArg.tag }

    private var listeners = ListenerList<() throws -> Void>()
    /// Whether anything listens to this ViewModel. SwiftUI's own subscriptions to
    /// `objectWillChange` do not count.
    public var hasListeners: Bool { !listeners.isEmpty }

    private let autoDispose = AutoDisposeController(ownedByViewModel: ())
    private var dependencyBinding: ViewModelDependencyBinding?
    private var taskScopeStorage: ViewModelTaskScope?

    /// The builder run that created this ViewModel, and then the one that
    /// returned it.
    private var construction = ConstructionTransaction.active
    private var isCleanedUp = false

    /// The builder run that builds this ViewModel right now. If it fails, nothing
    /// else releases what this ViewModel holds.
    private var ownBuild: ConstructionTransaction? {
        guard let construction, construction.isBuilding(self) else { return nil }
        return construction
    }

    /// Whether the builder of this ViewModel threw. The rollback has then released
    /// what the ViewModel registered, and nothing disposes it later.
    private var hasFailedToBuild: Bool { construction?.hasFailedToBuild(self) == true }

    /// Whether this ViewModel has been disposed, or its builder has thrown.
    public var isDisposed: Bool { isCleanedUp || hasFailedToBuild }

    /// Whether a call that uses this ViewModel comes too late.
    ///
    /// A later builder can return the object of a failed one again, for example
    /// one that a service locator keeps. The object then belongs to that builder.
    var isReleased: Bool {
        guard !isCleanedUp, let failed = construction, failed.hasFailedToBuild(self) else { return isCleanedUp }
        guard let running = failed.laterRun(building: self) else { return true }
        construction = running
        return false
    }

    #if DEBUG
    /// The spec arguments this instance was built from, as far as they can be
    /// compared. Emptied once a diagnostic has reported ignored ones.
    var debugBuildArguments: [AnyHashable?]?
    #endif

    /// Source-aware owner diagnostics for this ViewModel generation.
    @_spi(Internal) public let refHandler = ViewModelBindingHandler()

    /// Stable dependency scope owned by this object generation.
    ///
    /// `watch` forwards child notifications through this ViewModel to bindings
    /// watching it. `read` keeps ownership without that notification forwarding.
    /// Register explicit `listen` / `listenState` / `listenStateSelect` callbacks
    /// once during initialization for business reactions to a dependency.
    ///
    /// Accessing this after disposal, or after the builder of this ViewModel threw,
    /// is a programmer error and traps. Task cancellation is cooperative: a
    /// `taskScope` Task resumes after `await` even though disposal cancelled it, so
    /// check `Task.isCancelled` or `isDisposed` after every suspension point before
    /// touching dependencies.
    open var viewModelBinding: ViewModelBinding {
        precondition(
            !isReleased,
            "Cannot resolve dependencies from a disposed \(type(of: self)). "
                + "In async code, check Task.isCancelled / isDisposed after each await."
        )
        // The scope of a failed builder run is disposed.
        if let dependencyBinding, !dependencyBinding.isDisposed { return dependencyBinding }
        let ownBuild = ownBuild
        let created = ViewModelDependencyBinding(
            parent: self,
            parentHandler: refHandler,
            isBeingBuilt: ownBuild != nil
        )
        dependencyBinding = created
        releaseResourcesIfBuildFails()
        return created
    }

    var dependencyBindingIfCreated: ViewModelDependencyBinding? { dependencyBinding }

    /// Lazily created scope for unstructured Tasks owned by this ViewModel
    /// generation. Active Tasks are cancelled during ViewModel disposal, and
    /// completed Tasks remove themselves from the scope automatically.
    public var taskScope: ViewModelTaskScope {
        let isReleased = isReleased
        if let taskScopeStorage, taskScopeStorage.isDisposed == isReleased {
            return taskScopeStorage
        }
        let created = ViewModelTaskScope()
        if isReleased { created.dispose() }
        taskScopeStorage = created
        // A Task can retain its ViewModel, so deinit alone does not cancel it.
        releaseResourcesIfBuildFails()
        return created
    }

    /// The `objectWillChange` of a type without `@Published` properties. Combine finds
    /// it in a list of all such objects on every access, which takes longer the more
    /// there are. That of another type is `nil`, because its properties can replace it.
    private lazy var changePublisher = hasPublishedProperties ? nil : objectWillChange

    private var hasPublishedProperties: Bool {
        sequence(first: Mirror(reflecting: self), next: \.superclassMirror)
            .contains { $0.children.contains { $0.value is any PublishedProperty } }
    }

    public init() {}

    // MARK: - Listener API

    /// Subscribe to change notifications. Returns a closure that cancels the subscription.
    @discardableResult
    public func listen(onChanged: @escaping () throws -> Void) -> () -> Void {
        let token = listeners.add(onChanged)
        releaseResourcesIfBuildFails()
        return { [weak self] in self?.listeners.remove(token) }
    }

    /// Callbacks can hold this ViewModel, so they are released with it.
    func removeListeners() { listeners.removeAll() }

    /// Fan out a change notification to all subscribers.
    ///
    /// Also emits `objectWillChange` so SwiftUI views holding the instance via
    /// `@StateObject` / `@ObservedObject` re-render on the next run loop tick.
    ///
    /// After the instance has been disposed this is a no-op (logged at debug level).
    public func notifyListeners() {
        if isReleased {
            viewModelLog("\(type(of: self)): notifyListeners after Disposed")
            return
        }
        runInViewModelUpdateTransaction {
            (changePublisher ?? objectWillChange).send()
            for token in listeners.tokens {
                guard let callback = listeners[token] else { continue }
                do {
                    try callback()
                } catch {
                    reportViewModelError(
                        error, type: .listener, context: "notifyListeners error")
                }
            }
        }
    }

    /// Run `block` synchronously and notify exactly once after success.
    /// A thrown error is propagated and does not produce a notification.
    public func update(_ block: () throws -> Void) rethrows {
        try block()
        notifyListeners()
    }

    /// `async` counterpart of `update(_:)`.
    public func update(_ block: () async throws -> Void) async rethrows {
        try await block()
        notifyListeners()
    }

    /// Register a cleanup closure. All registered blocks run in registration order
    /// during `onDispose`. Dependencies can no longer be resolved then; cleanup that
    /// needs one belongs in an `onDispose(_:)` override, before `super`.
    ///
    /// If this ViewModel is already disposed, `block` runs immediately. Async setup
    /// that finishes after disposal can therefore still register the resource it
    /// opened.
    public func addDispose(_ block: @escaping () -> Void) {
        if isReleased { return block() }
        autoDispose.addDispose(block)
        releaseResourcesIfBuildFails()
    }

    /// Keeps this ViewModel alive until its builder ends, so that cleanup can use it
    /// even after an initializer threw.
    func releaseResourcesIfBuildFails() {
        ownBuild?.register {
            // A nested builder can have returned it as well. It then lives on.
            guard self.hasFailedToBuild else { return }
            self.releaseResources()
            self.removeListeners()
        }
    }

    /// Cleanup runs while the dependencies that it uses still exist.
    private func releaseResources() {
        taskScopeStorage?.dispose()
        autoDispose.dispose()
        dependencyBinding?.dispose()
    }

    // MARK: - InstanceLifeCycle

    /// Called by the registry immediately after the instance is stored. Always call
    /// `super` when overriding.
    open func onCreate(_ arg: InstanceArg) {
        instanceArg = arg
        construction = ConstructionTransaction.active
        Self.notifyLifecycles { $0.onCreate(self, arg: arg) }
    }

    open func onBind(_ arg: InstanceArg, bindingId: String) {
        Self.notifyLifecycles { $0.onBind(self, arg: arg, bindingId: bindingId) }
    }

    open func onUnbind(_ arg: InstanceArg, bindingId: String) {
        Self.notifyLifecycles { $0.onUnbind(self, arg: arg, bindingId: bindingId) }
    }

    open func onDispose(_ arg: InstanceArg) {
        // A builder can return one object for several keys, which then have a
        // handle each.
        guard !isCleanedUp else { return }
        isCleanedUp = true
        releaseResources()
        refHandler.dispose()
        dispose()
        Self.notifyLifecycles { $0.onDispose(self, arg: arg) }
        removeListeners()
    }

    /// Subclass hook for custom teardown. No `super` call needed; the base does nothing.
    open func dispose() {}
}

private protocol PublishedProperty {}
extension Published: PublishedProperty {}
