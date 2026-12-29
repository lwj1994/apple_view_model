import Foundation

/// Host that owns, shares, and tears down `ViewModel` instances.
///
/// Equivalent to the Dart `mixin class ViewModelBinding`. Two use patterns:
///
/// 1. **Plain Swift classes** — instantiate `ViewModelBinding()` directly, call
///    `watch` / `read` / `listen`, and invoke `dispose()` when done.
/// 2. **UI hosts** — SwiftUI and UIKit layers use the `HostedViewModelBinding`
///    subclass, which forwards change notifications through an injectable
///    `refresh` closure.
///
/// ViewModels acquired from a binding have their reference counts incremented;
/// when the binding is disposed, the counts are decremented and any ViewModel
/// whose count reaches zero (and is not `aliveForever`) is disposed
/// automatically.
@MainActor
open class ViewModelBinding {

    // MARK: - Construction-time dependency context

    /// Stack of bindings currently building a ViewModel. The top of the stack is
    /// the binding running `factory.build()` right now; once that build returns,
    /// the binding is popped.
    ///
    /// Replaces the previous `@TaskLocal current`: the build chain is fully
    /// synchronous and `@MainActor`-isolated, so a plain stack gives us the
    /// "current builder" semantics without TaskLocal's surprising boundaries
    /// (`Task.detached` not inheriting it, two unrelated Tasks each seeing
    /// their own view, etc.).
    private static var buildingStack: [ViewModelBinding] = []

    /// Top of the construction stack, or `nil` when no VM is being built.
    /// Read by `ViewModelBindingHandler` as a fallback while a VM's `init()`
    /// runs (before `refHandler.addRef(...)` has populated the handler).
    @_spi(Internal) public static var currentBuilding: ViewModelBinding? {
        buildingStack.last
    }

    /// Run `body` with `binding` pushed as the current builder. Pops on exit
    /// (including via thrown errors).
    @_spi(Internal) public static func withBuilding<R>(
        _ binding: ViewModelBinding,
        _ body: () throws -> R
    ) rethrows -> R {
        buildingStack.append(binding)
        defer { buildingStack.removeLast() }
        return try body()
    }

    // MARK: - Identity and state

    /// Globally unique id used to key reference counts on `InstanceHandle`.
    public let id: String = "Binding#\(UUID().uuidString)"

    var isDependencyBinding: Bool { false }

    /// Whether `onUpdate` runs with each notification, instead of once after all of
    /// them have been delivered.
    var updatesImmediately: Bool { false }

    public private(set) var isDisposed: Bool = false

    public var isPaused: Bool { pauseController.isPaused }

    /// Registered VMs for which we are listening to `notifyListeners`.
    /// Used to de-duplicate repeated `addListener` calls on the same VM.
    private var watchedViewModels: [ObjectIdentifier: () -> Void] = [:]

    private var disposes: [() -> Void] = []

    /// `listen*` registrations by cache identity. Unlike a getter they are not
    /// evaluated again after a recycle, so each one stays here and moves to the
    /// replacement when this binding resolves it.
    private var subscriptions: [InstanceIdentity: [BindingSubscription]] = [:]

    /// Set to true when a notification arrives while we are paused. Drained on resume.
    private var hasMissedUpdates: Bool = false

    private var instanceAttachingHook: ((any _AnyHandle, ViewModel) throws -> Void)?
    private var instanceAttachedHook: ((any _AnyHandle, ViewModel) -> (() -> Void)?)?
    private var instanceDetachedHook: ((any _AnyHandle, ViewModel) -> (() -> Void)?)?
    private let defaultViewModelKey = AnyHashable(ViewModelPrivateKey())

    /// Handles already resolved through a spec and directly owned by this binding.
    private var resolvedHandles: [InstanceIdentity: any _AnyHandle] = [:]

    private lazy var instanceController: AutoDisposeInstanceController = {
        AutoDisposeInstanceController(
            binding: self,
            onHandleDisposing: { [weak self] in self?.handleInstanceChange() },
            onInstanceAttaching: { [weak self] handle, viewModel in
                try self?.instanceAttachingHook?(handle, viewModel)
            },
            onInstanceAttached: { [weak self] handle, viewModel in
                self?.handleInstanceAttached(handle, viewModel: viewModel)
            },
            onInstanceDetached: { [weak self] handle, viewModel in
                self?.handleInstanceDetached(handle, viewModel: viewModel)
            }
        )
    }()

    private var installedPauseController: PauseAwareController?

    public var pauseController: PauseAwareController {
        if let installedPauseController { return installedPauseController }
        let created = makePauseController()
        installedPauseController = created
        return created
    }

    public init() {}

    static func aliveForeverKeyValidationError(
        configuredKey: AnyHashable?,
        aliveForever: Bool
    ) -> String? {
        guard aliveForever, configuredKey == nil else { return nil }
        return "An aliveForever ViewModel must use an explicit key. "
            + "aliveForever retains the instance after ownership reaches zero, so "
            + "an unkeyed binding-private identity would not be globally reachable."
    }

    /// A resolved ViewModel is being recycled. Its host refreshes even while it is
    /// paused, because it still shows a disposed ViewModel.
    private func handleInstanceChange() { requestUpdate(isForced: true) }

    private func requestUpdate(isForced: Bool) {
        if updatesImmediately {
            onUpdate()
        } else {
            requestViewModelBindingRefresh(self, isForced: isForced)
        }
    }

    /// Runs `onUpdate` for the changes of one propagation.
    func refreshAfterPropagation(isForced: Bool) {
        // A listener that ran later can have paused this binding.
        if isPaused, !isForced { hasMissedUpdates = true } else { onUpdate() }
    }

    private func handleInstanceAttached(_ handle: any _AnyHandle, viewModel: ViewModel) -> (() -> Void)? {
        let publish = instanceAttachedHook?(handle, viewModel)
        return { [weak self] in
            self?.resumeSubscriptions(to: handle.identity, on: viewModel)
            publish?()
        }
    }

    private func handleInstanceDetached(_ handle: any _AnyHandle, viewModel: ViewModel) -> (() -> Void)? {
        let identity = handle.identity
        if resolvedHandles[identity] === handle { resolvedHandles.removeValue(forKey: identity) }
        watchedViewModels.removeValue(forKey: ObjectIdentifier(viewModel))?()
        // Only a recycle can be followed by a replacement; an unbind ends them.
        releaseSubscriptions(to: identity, on: viewModel, expectsReplacement: handle.isDisposedAny)
        return instanceDetachedHook?(handle, viewModel)
    }

    private func resumeSubscriptions(to identity: InstanceIdentity, on viewModel: ViewModel) {
        guard let registered = subscriptions[identity] else { return }
        let current = registered.filter { !$0.isObsolete }
        subscriptions[identity] = current.isEmpty ? nil : current
        // A listener told earlier about a recycle can resolve the replacement
        // before this binding has been told, so some may still be attached to the
        // recycled generation.
        for subscription in current { subscription.attach(to: viewModel) }
        // Releases the obsolete ones here, for the same reason as in `dispose()`.
        withExtendedLifetime(registered) {}
    }

    private func releaseSubscriptions(
        to identity: InstanceIdentity,
        on viewModel: ViewModel,
        expectsReplacement: Bool
    ) {
        guard let registered = subscriptions[identity] else { return }
        if !expectsReplacement {
            let remaining = registered.filter { !$0.isAttached(to: viewModel) }
            subscriptions[identity] = remaining.isEmpty ? nil : remaining
        }
        for subscription in registered where subscription.isAttached(to: viewModel) {
            subscription.detach()
        }
    }

    /// Override to install default pause providers for a subclass.
    open func makePauseController() -> PauseAwareController {
        let controller = PauseAwareController(
            onPause: { [weak self] in self?.onPause() },
            onResume: { [weak self] in self?.onResume() }
        )
        // A provider that an override adds can pause at once, and `onPause` can read
        // `isPaused` then.
        installedPauseController = controller
        return controller
    }

    // MARK: - Hooks

    /// Called after watched ViewModels change. Subclasses override this to refresh
    /// their UI.
    ///
    /// One synchronous propagation calls it once, after every notification has been
    /// delivered, even when several ViewModels changed, so it reads final values. It
    /// is called again only if the `onUpdate` of another binding then changes
    /// something this one watches; changes this method makes itself do not call it
    /// again. Use `listen` / `listenState` / `listenStateSelect` for reactions that
    /// must see every transition.
    ///
    /// It is also called when a resolved ViewModel is recycled, even while this
    /// binding is paused, and once after a pause that missed updates.
    open func onUpdate() {}

    open func onPause() {}

    open func onResume() {
        guard hasMissedUpdates else { return }
        hasMissedUpdates = false
        viewModelLog("\(type(of: self)) resumed with missed updates; refreshing once")
        requestUpdate(isForced: false)
    }

    // MARK: - Public API

    /// Primary resolution API. Resolve or create from a stable spec/factory,
    /// establish ownership, and subscribe to ViewModel notifications.
    @discardableResult
    public func watch<VM: ViewModel>(_ factory: any ViewModelFactory<VM>) -> VM {
        failFastResolution { try watchThrowing(factory) }
    }

    /// Recoverable counterpart of `watch(_:)`.
    ///
    /// Builder failures, reset conflicts, and dependency-cycle validation are
    /// surfaced to the caller without terminating the process.
    @discardableResult
    public func watchThrowing<VM: ViewModel>(
        _ factory: any ViewModelFactory<VM>
    ) throws -> VM {
        try resolve(factory, listen: true)
    }

    /// Primary resolution API. Resolve or create from a stable spec/factory
    /// without subscribing to ViewModel notifications. Ownership and handle
    /// disposal observation are still established.
    @discardableResult
    public func read<VM: ViewModel>(_ factory: any ViewModelFactory<VM>) -> VM {
        failFastResolution { try readThrowing(factory) }
    }

    /// Recoverable counterpart of `read(_:)`.
    @discardableResult
    public func readThrowing<VM: ViewModel>(
        _ factory: any ViewModelFactory<VM>
    ) throws -> VM {
        try resolve(factory, listen: false)
    }

    /// Advanced lookup-only API. Find an already-created ViewModel by key or tag
    /// and subscribe. Throws on miss and never creates an instance. Prefer
    /// `watch(_:)` with a stable spec for normal dependency resolution.
    /// Without a key, selects the newest matching instance by creation order.
    /// Reading an older instance does not change that order. Ambiguous tag
    /// queries emit a diagnostic in DEBUG builds when logging is enabled.
    public func watchCached<VM: ViewModel>(key: AnyHashable? = nil, tag: AnyHashable? = nil) throws -> VM {
        try lookUp(key: key, tag: tag, listen: true)
    }

    /// Advanced lookup-only API. Like `watchCached` but does not subscribe.
    /// Prefer `read(_:)` with a stable spec for normal dependency resolution.
    /// With neither key nor tag, returns the newest cached instance of `VM`.
    public func readCached<VM: ViewModel>(key: AnyHashable? = nil, tag: AnyHashable? = nil) throws -> VM {
        try lookUp(key: key, tag: tag, listen: false)
    }

    /// Advanced lookup-only API that returns `nil` on a cache miss.
    /// Prefer `watch(_:)` with a stable spec for normal dependency resolution.
    public func maybeWatchCached<VM: ViewModel>(
        key: AnyHashable? = nil,
        tag: AnyHashable? = nil
    ) -> VM? {
        try? maybeWatchCachedThrowing(key: key, tag: tag)
    }

    /// Recoverable counterpart of `maybeWatchCached` that preserves unexpected
    /// non-ViewModel errors. The source-compatible non-throwing API remains the
    /// convenient lookup form used by existing callers.
    public func maybeWatchCachedThrowing<VM: ViewModel>(
        key: AnyHashable? = nil,
        tag: AnyHashable? = nil
    ) throws -> VM? {
        do {
            return try watchCached(key: key, tag: tag)
        } catch is ViewModelError {
            return nil
        } catch {
            throw error
        }
    }

    /// Advanced lookup-only API that returns `nil` on a cache miss.
    /// Prefer `read(_:)` with a stable spec for normal dependency resolution.
    public func maybeReadCached<VM: ViewModel>(
        key: AnyHashable? = nil,
        tag: AnyHashable? = nil
    ) -> VM? {
        try? maybeReadCachedThrowing(key: key, tag: tag)
    }

    /// Recoverable counterpart of `maybeReadCached` that preserves unexpected
    /// non-ViewModel errors.
    public func maybeReadCachedThrowing<VM: ViewModel>(
        key: AnyHashable? = nil,
        tag: AnyHashable? = nil
    ) throws -> VM? {
        do {
            return try readCached(key: key, tag: tag)
        } catch is ViewModelError {
            return nil
        } catch {
            throw error
        }
    }

    /// Advanced lookup-only API. Fetch every existing instance with a tag and
    /// subscribe to each match. Prefer specs for normal dependency resolution.
    public func watchCachesByTag<VM: ViewModel>(_ tag: AnyHashable) -> [VM] {
        failFastResolution { try watchCachesByTagThrowing(tag) }
    }

    /// Recoverable counterpart of `watchCachesByTag(_:)`.
    public func watchCachesByTagThrowing<VM: ViewModel>(
        _ tag: AnyHashable
    ) throws -> [VM] {
        let vms: [VM] = try instanceController.getInstancesByTag(VM.self, tag: tag)
        for vm in vms { addListener(vm) }
        return vms
    }

    /// Advanced lookup-only API. Fetch every existing instance with a tag
    /// without subscribing. Instances are still bound so lifecycle cleanup
    /// happens on dispose; handle disposal is still observed. Prefer specs
    /// for normal dependency resolution.
    public func readCachesByTag<VM: ViewModel>(_ tag: AnyHashable) -> [VM] {
        failFastResolution { try readCachesByTagThrowing(tag) }
    }

    /// Recoverable counterpart of `readCachesByTag(_:)`.
    public func readCachesByTagThrowing<VM: ViewModel>(
        _ tag: AnyHashable
    ) throws -> [VM] {
        try instanceController.getInstancesByTag(VM.self, tag: tag)
    }

    /// Listen for changes of the ViewModel that `factory` resolves, until this
    /// binding is disposed or unbinds it.
    ///
    /// After `recycle`, the listener follows the replacement as soon as this binding
    /// resolves the same type and key again. A binding that only listens must call
    /// `read(_:)` with the spec to follow it, for example in `onUpdate`. This also
    /// applies to `listenState` and `listenStateSelect`.
    public func listen<VM: ViewModel>(
        _ factory: any ViewModelFactory<VM>,
        onChanged: @escaping () throws -> Void
    ) {
        addSubscription(factory) { $0.listen(onChanged: onChanged) }
    }

    /// Observe actual transitions. `previous` has type `S`, including `nil`
    /// only when `S` itself is optional; registration does not emit an event.
    public func listenState<VM, S>(
        _ factory: any ViewModelFactory<VM>,
        onChanged: @escaping (S, S) throws -> Void
    ) where VM: StateViewModel<S> {
        addSubscription(factory) { $0.listenState(onChanged: onChanged) }
    }

    public func listenStateSelect<VM, S, R: Equatable>(
        _ factory: any ViewModelFactory<VM>,
        selector: @escaping (S) -> R,
        equals: ((R, R) -> Bool)? = nil,
        onChanged: @escaping (R, R) throws -> Void
    ) where VM: StateViewModel<S> {
        addSubscription(factory) {
            $0.listenStateSelect(selector: selector, equals: equals, onChanged: onChanged)
        }
    }

    /// Observe a selected value that supplies its own equality policy, without
    /// requiring the selected type to conform to `Equatable`.
    public func listenStateSelect<VM, S, R>(
        _ factory: any ViewModelFactory<VM>,
        selector: @escaping (S) -> R,
        equals: @escaping (R, R) -> Bool,
        onChanged: @escaping (R, R) throws -> Void
    ) where VM: StateViewModel<S> {
        addSubscription(factory) {
            $0.listenStateSelect(selector: selector, equals: equals, onChanged: onChanged)
        }
    }

    /// Release this binding's direct ownership and subscriptions for one VM.
    /// Other bindings and parent dependency paths keep their ownership. The VM
    /// is disposed only when its final owner leaves and `aliveForever` is false.
    /// A later `watch` / `read` attaches normally, creating a generation if needed.
    /// Calling this again, or with an instance this binding does not own, is a no-op.
    public func unbind<VM: ViewModel>(_ viewModel: VM) {
        instanceController.unbind(viewModel)
    }

    /// Force-dispose a specific ViewModel. Subsequent `watch` / `read` calls will
    /// rebuild it.
    public func recycle<VM: ViewModel>(_ viewModel: VM) {
        precondition(
            InstanceManager.shared.recycle(viewModel),
            "Cannot recycle \(VM.self): instance not found in registry."
        )
    }

    // MARK: - Pause provider management

    public func addPauseProvider(_ provider: any ViewModelBindingPauseProvider) {
        pauseController.addProvider(provider)
    }

    public func removePauseProvider(_ provider: any ViewModelBindingPauseProvider) {
        pauseController.removeProvider(provider)
    }

    // MARK: - Teardown

    open func dispose() {
        if isDisposed { return }
        isDisposed = true
        resolvedHandles.removeAll()
        for disposer in Array(watchedViewModels.values) { disposer() }
        watchedViewModels.removeAll()
        // Releasing a listener can run the `deinit` of an object that it owns, which
        // can call this binding again, so let the access to the dictionary end first.
        let registered = subscriptions
        subscriptions = [:]
        for subscription in registered.values.joined() { subscription.detach() }
        for d in disposes {
            d()
        }
        disposes.removeAll()
        pauseController.dispose()
        instanceController.dispose()
    }

    // MARK: - Internals

    private func requireNotDisposed<VM: ViewModel>(resolving type: VM.Type) throws {
        if isDisposed { throw ViewModelError("Cannot get \(type): binding is disposed.") }
    }

    /// Cache-only resolution: by key if there is one, otherwise the newest match.
    private func lookUp<VM: ViewModel>(
        key: AnyHashable?,
        tag: AnyHashable?,
        listen: Bool
    ) throws -> VM {
        try requireNotDisposed(resolving: VM.self)
        var arg = InstanceArg(tag: tag)
        if let key {
            // 只有 key 不可解析才允许回退；所有权连接失败必须保留原始错误。
            let canFallBack = try tag != nil
                && !InstanceManager.shared.containsLiveKey(VM.self, key: key)
            if !canFallBack { arg = InstanceArg(key: key) }
        }
        let vm = try instanceController.getInstance(VM.self, factory: InstanceFactory(arg: arg))
        if listen { addListener(vm) }
        return vm
    }

    private func resolve<VM: ViewModel>(
        _ factory: any ViewModelFactory<VM>,
        listen: Bool
    ) throws -> VM {
        let vm = try resolveHandle(factory).requireInstance()
        if listen { addListener(vm) }
        return vm
    }

    /// Resolve a spec, reusing an already-owned handle before entering the registry.
    ///
    /// The full registry call runs with this binding on the construction stack,
    /// covering both `init()` and `onCreate(_:)`. A ViewModel that resolves a
    /// child during construction creates its own stable dependency binding and
    /// uses the stack only to discover the initial external owner. Afterward,
    /// that generation-owned binding is independent of any particular root.
    private func resolveHandle<VM: ViewModel>(
        _ factory: any ViewModelFactory<VM>
    ) throws -> InstanceHandle<VM> {
        try requireNotDisposed(resolving: VM.self)
        let configuredKey = factory.key()
        let aliveForever = factory.aliveForever()
        if let validationError = Self.aliveForeverKeyValidationError(
            configuredKey: configuredKey,
            aliveForever: aliveForever
        ) {
            throw ViewModelError(validationError)
        }
        let key = configuredKey ?? defaultViewModelKey
        let identity = InstanceIdentity(type: ObjectIdentifier(VM.self), key: key)
        if let cached = resolvedHandles[identity] as? InstanceHandle<VM>, canReuse(cached) {
            #if DEBUG
            if configuredKey == nil { warnAboutIgnoredArguments(of: factory, resolving: cached) }
            #endif
            return cached
        }

        let instanceFactory = InstanceFactory<VM>(
            builder: { try factory.buildThrowing() },
            arg: InstanceArg(key: key, tag: factory.tag(), aliveForever: aliveForever)
        )
        // One propagation: a constructor can change a ViewModel that a binding
        // watches, whose refresh may resolve this one and has to find it.
        func resolveInRegistry() throws -> InstanceHandle<VM> {
            try runInViewModelUpdateTransaction {
                try ViewModelBinding.withBuilding(self) {
                    try instanceController.getHandle(VM.self, factory: instanceFactory)
                }
            }
        }
        var handle = try resolveInRegistry()
        // Such a refresh can also release or recycle this one, or dispose this
        // binding. Once is enough, unless every refresh does it.
        if !isDisposed, !holds(handle) { handle = try resolveInRegistry() }
        try requireNotDisposed(resolving: VM.self)
        guard holds(handle) else {
            throw ViewModelError("\(VM.self) was released while it was being resolved.")
        }
        resolvedHandles[identity] = handle
        #if DEBUG
        if configuredKey == nil { warnAboutIgnoredArguments(of: factory, resolving: handle) }
        #endif
        return handle
    }

    private func holds(_ handle: any _AnyHandle) -> Bool {
        !handle.isDisposedAny && handle.containsDirectBinding(id)
    }

    /// Propagated parent ownership alone is insufficient: both direct ownership
    /// records must still exist before skipping bind/addRef.
    private func canReuse<VM: ViewModel>(_ handle: InstanceHandle<VM>) -> Bool {
        guard holds(handle), !InstanceManager.shared.isResetting, let instance = handle.value else {
            return false
        }
        return !instance.isDisposed && instance.refHandler.hasDirectRef(self)
    }

    #if DEBUG
    /// Warns once per instance when an unkeyed spec is called with other values
    /// than the ones its cached instance was built from.
    private func warnAboutIgnoredArguments<VM: ViewModel>(
        of factory: any ViewModelFactory<VM>,
        resolving handle: InstanceHandle<VM>
    ) {
        guard let viewModel = handle.value else { return }
        let arguments = (factory as? ViewModelSpec<VM>)?.debugArguments ?? []
        guard let built = viewModel.debugBuildArguments else {
            viewModel.debugBuildArguments = arguments.map(Self.plainValue)
            return
        }
        guard ViewModel.config.isLoggingEnabled, built.count == arguments.count else { return }
        let requested = arguments.map(Self.plainValue)
        for case let (old?, new?) in zip(built, requested) where old != new {
            viewModel.debugBuildArguments = []
            InstanceManager.shared.debugWarningHandler(
                "AppleViewModel warning: \(VM.self) was built with \(old) but is now requested "
                    + "with \(new). The spec has no key, so the first instance is reused and the "
                    + "new argument is ignored. Derive the key from the arguments, for example "
                    + "`key: { AnyHashable($0) }`, to get one instance per value."
            )
            return
        }
    }

    /// `nil` for what two calls cannot be compared by, such as NaN, which differs even
    /// from itself.
    private static func plainValue(_ argument: Any) -> AnyHashable? {
        var limit = 100
        guard let value = argument as? AnyHashable, isPlain(value.base, &limit), value == value else {
            return nil
        }
        return value
    }

    /// Whether `value` consists only of values, and of no more than `limit`. A class
    /// instance or a closure can be new on every call without meaning anything new, and
    /// keeping one could also keep the page alive that it belongs to. A collection can be
    /// large, and a recursive value too deep to look into.
    private static func isPlain(_ value: Any, _ limit: inout Int) -> Bool {
        limit -= 1
        if value is URL { return true } // It wraps an object.
        guard limit > 0, !(value is Data) else { return false }
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .class, .collection, .dictionary, .set: return false
        case .tuple: break // What an enum case holds.
        default: guard value is AnyHashable else { return false }
        }
        for child in mirror.children where !isPlain(child.value, &limit) { return false }
        return true
    }
    #endif

    /// Refresh this binding when `vm` changes. Calls are deduplicated per VM.
    private func addListener(_ vm: ViewModel) {
        let key = ObjectIdentifier(vm)
        if watchedViewModels[key] != nil { return }
        watchedViewModels[key] = vm.listen(onChanged: { [weak self] in
            guard let self, !self.isDisposed else { return }
            if self.isPaused {
                self.hasMissedUpdates = true
                viewModelLog("\(type(of: self)) paused, delay rebuild")
                return
            }
            self.requestUpdate(isForced: false)
        })
    }

    private func addSubscription<VM: ViewModel>(
        _ factory: any ViewModelFactory<VM>,
        attach: @escaping (VM) -> () -> Void
    ) {
        failFastResolution {
            let handle = try resolveHandle(factory)
            let subscription = BindingSubscription(attach: { attach($0 as! VM) })
            subscription.attach(to: try handle.requireInstance())
            subscriptions[handle.identity, default: []].append(subscription)
        }
    }

    func installDependencyHooks(
        attaching: @escaping (any _AnyHandle, ViewModel) throws -> Void,
        attached: @escaping (any _AnyHandle, ViewModel) -> (() -> Void)?,
        detached: @escaping (any _AnyHandle, ViewModel) -> (() -> Void)?
    ) {
        instanceAttachingHook = attaching
        instanceAttachedHook = attached
        instanceDetachedHook = detached
    }

    private func failFastResolution<Result>(
        _ operation: () throws -> Result
    ) -> Result {
        do {
            return try operation()
        } catch {
            preconditionFailure("ViewModel resolution failed: \(error)")
        }
    }
}

/// One `listen*` registration, attached to one ViewModel generation at a time.
@MainActor
private final class BindingSubscription {
    private let listen: (ViewModel) -> () -> Void
    private let resetCount = InstanceManager.shared.resetCount
    private var viewModel: ViewModel?
    private var cancel: (() -> Void)?

    init(attach: @escaping (ViewModel) -> () -> Void) { listen = attach }

    /// Whether `ViewModel.reset()` ended the runtime it was registered in.
    var isObsolete: Bool { resetCount != InstanceManager.shared.resetCount }

    func isAttached(to value: ViewModel) -> Bool { viewModel === value }

    /// Moves to `value` from the generation it is attached to, if any.
    func attach(to value: ViewModel) {
        guard !isAttached(to: value) else { return }
        detach()
        viewModel = value
        cancel = listen(value)
    }

    func detach() {
        cancel?()
        cancel = nil
        viewModel = nil
    }
}

// MARK: - @_spi(Internal) access for framework-internal call sites

@_spi(Internal)
public extension ViewModelBinding {
    /// Bind a VM to this binding's lifetime without going through `watch` / `read`.
    /// Used by the pause provider plumbing and other internal tests.
    func _registerListenerDisposer(_ disposer: @escaping () -> Void) {
        disposes.append(disposer)
    }
}
