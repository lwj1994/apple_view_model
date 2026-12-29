import XCTest
@_spi(Internal) @testable import AppleViewModel

@MainActor
private final class ListenedViewModel: StateViewModel<Int> {
    init() { super.init(state: 0, equals: ==) }
}

/// Runs a cancellation when it is released, as a Combine cancellable does.
private final class CancelsOnDeinit {
    private let cancel: () -> Void
    init(_ cancel: @escaping () -> Void) { self.cancel = cancel }
    deinit { cancel() }
}

@MainActor
final class ListenerListTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TestEnv.reset()
    }

    private func delivered(_ list: ListenerList<String>) -> [String] { list.tokens.compactMap { list[$0] } }

    func test_registrationsKeepTheirOrderAndAreRemovedIndependently() {
        var list = ListenerList<String>()
        XCTAssertTrue(list.isEmpty)
        let tokens = ["a", "b", "a", "c"].map { list.add($0) }
        XCTAssertEqual(delivered(list), ["a", "b", "a", "c"])

        XCTAssertEqual(list.remove(tokens[0]), "a")
        XCTAssertNil(list.remove(tokens[0]))
        XCTAssertEqual(delivered(list), ["b", "a", "c"])

        list.removeAll()
        XCTAssertTrue(list.isEmpty)
        XCTAssertNil(list.remove(tokens[1]))
        // A token of a removed registration never names a later one.
        let next = list.add("d")
        XCTAssertFalse(tokens.contains(next))
        XCTAssertEqual(delivered(list), ["d"])
    }

    func test_removedTokensDoNotPileUp() {
        var list = ListenerList<Int>()
        let kept = list.add(-1)
        for value in 0..<1000 { list.remove(list.add(value)) }

        XCTAssertLessThan(list.tokens.count, 10)
        XCTAssertEqual(list[kept], -1)
    }

    /// Releasing a callback can run the `deinit` of an object that it owns, which
    /// removes another callback from the same list. That is a second access to the
    /// list, and Swift ends the process if the first one has not finished.
    func test_releasedCallbackCanCancelAnotherRegistration() {
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        let spec = ViewModelSpec<ListenedViewModel> { ListenedViewModel() }
        let viewModel = binding.read(spec)
        var calls = 0

        let cancelOther = viewModel.listen { calls += 1 }
        let cancelOtherState = viewModel.listenState { _, _ in calls += 1 }
        var owned: CancelsOnDeinit? = CancelsOnDeinit(cancelOther)
        var ownedState: CancelsOnDeinit? = CancelsOnDeinit(cancelOtherState)
        let cancel = viewModel.listen { [owned] in withExtendedLifetime(owned) {} }
        let cancelState = viewModel.listenState { [ownedState] _, _ in withExtendedLifetime(ownedState) {} }
        owned = nil
        ownedState = nil

        cancel()
        cancelState()
        viewModel.setState(1)

        XCTAssertEqual(calls, 0)
        XCTAssertFalse(viewModel.hasListeners)
    }

    func test_disposalCanReleaseACallbackThatCancelsAnotherRegistration() {
        let binding = ViewModelBinding()
        let spec = ViewModelSpec<ListenedViewModel> { ListenedViewModel() }
        let viewModel = binding.read(spec)
        for _ in 0..<2 {
            let owned = CancelsOnDeinit(viewModel.listen {})
            let ownedState = CancelsOnDeinit(viewModel.listenState { _, _ in })
            viewModel.listen { withExtendedLifetime(owned) {} }
            viewModel.listenState { _, _ in withExtendedLifetime(ownedState) {} }
        }

        binding.dispose()

        XCTAssertTrue(viewModel.isDisposed)
        XCTAssertFalse(viewModel.hasListeners)
    }

    /// The binding keeps its `listen*` callbacks itself, to continue after a recycle.
    func test_disposedBindingCanReleaseAListenerThatStillUsesIt() {
        let spec = ViewModelSpec<ListenedViewModel> { ListenedViewModel() }
        let otherSpec = ViewModelSpec<ListenedViewModel>(key: "other") { ListenedViewModel() }
        let keeper = ViewModelBinding()
        let binding = ViewModelBinding()
        defer { keeper.dispose() }
        let other = keeper.read(otherSpec)
        for _ in 0..<2 { listen(spec, on: binding) { binding.unbind(other) } }
        for listened in [spec, otherSpec] { binding.listen(listened) {} }

        binding.dispose()

        XCTAssertEqual(other.refHandler.owners.map(\.id), [keeper.id])
        XCTAssertFalse(other.hasListeners)
    }

    func test_bindingCanReleaseAListenerFromBeforeAResetThatStillUsesIt() {
        let spec = ViewModelSpec<ListenedViewModel>(key: "listened") { ListenedViewModel() }
        let otherSpec = ViewModelSpec<ListenedViewModel>(key: "other") { ListenedViewModel() }
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        var other: ListenedViewModel?
        listen(spec, on: binding) { if let other { binding.unbind(other) } }

        ViewModel.reset()
        binding.listen(otherSpec) {}
        other = binding.read(otherSpec)
        binding.read(spec)

        XCTAssertEqual(other?.isDisposed, true)
        XCTAssertEqual(other?.hasListeners, false)
    }

    /// Runs `released` when the binding lets go of the listener.
    private func listen(
        _ spec: ViewModelSpec<ListenedViewModel>,
        on binding: ViewModelBinding,
        released: @escaping @MainActor () -> Void
    ) {
        let owned = CancelsOnDeinit { MainActor.assumeIsolated { released() } }
        binding.listen(spec) { withExtendedLifetime(owned) {} }
    }

    func test_removedObserverCanRemoveAnotherOne() {
        final class Observer: ViewModelLifecycle {
            var owned: CancelsOnDeinit?
        }
        let removeOther = ViewModel.addLifecycle(Observer())
        let remove: () -> Void
        do {
            let observer = Observer()
            observer.owned = CancelsOnDeinit(removeOther)
            remove = ViewModel.addLifecycle(observer)
        }
        remove()

        for _ in 0..<2 {
            let removeNext = ViewModel.addLifecycle(Observer())
            let observer = Observer()
            observer.owned = CancelsOnDeinit(removeNext)
            ViewModel.addLifecycle(observer)
        }
        ViewModel.reset()
    }
}
