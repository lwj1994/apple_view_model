import XCTest
@_spi(Internal) @testable import AppleViewModel

@MainActor
private final class NumberViewModel: StateViewModel<Int> {
    init() { super.init(state: 0, equals: ==) }
    func set(_ value: Int) { setState(value) }
}

@MainActor private let sourceSpec = ViewModelSpec<NumberViewModel>(key: "refresh-source") { NumberViewModel() }
@MainActor private let otherSpec = ViewModelSpec<NumberViewModel>(key: "refresh-other") { NumberViewModel() }

/// One number for every stage of a cascade.
@MainActor private let stageSpec = ViewModelSpecWithArg<NumberViewModel, Int>(
    builder: { _ in NumberViewModel() },
    key: { "refresh-stage-\($0)" }
)

/// Derives its value from the source.
@MainActor
private final class BranchViewModel: ViewModel {
    private(set) var value = 0

    override init() {
        super.init()
        viewModelBinding.listen(sourceSpec) { [weak self] in
            guard let self else { return }
            self.update { self.value = self.viewModelBinding.read(sourceSpec).state }
        }
    }
}

@MainActor private let leftSpec = ViewModelSpec<BranchViewModel>(key: "refresh-left") { BranchViewModel() }
@MainActor private let rightSpec = ViewModelSpec<BranchViewModel>(key: "refresh-right") { BranchViewModel() }

@MainActor
private final class TotalViewModel: ViewModel {
    var total: Int { viewModelBinding.watch(leftSpec).value + viewModelBinding.watch(rightSpec).value }
}

/// Counts its refreshes and runs `hook` for each of them.
@MainActor
private final class HookBinding: ViewModelBinding {
    private let hook: (HookBinding) -> Void
    private(set) var updates = 0

    init(_ hook: @escaping (HookBinding) -> Void = { _ in }) {
        self.hook = hook
        super.init()
    }

    var source: NumberViewModel { read(sourceSpec) }
    var other: NumberViewModel { read(otherSpec) }

    override func onUpdate() {
        super.onUpdate()
        updates += 1
        hook(self)
    }
}

/// Changes the source for the others in every refresh. It ends at 1000, so a test
/// fails instead of hanging when nothing else stops a loop.
@MainActor
private func bump(_ binding: HookBinding) {
    if binding.source.state < 1000 { binding.source.set(binding.source.state + 1) }
}

@MainActor
final class RefreshPropagationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TestEnv.reset()
    }

    // MARK: - One refresh with final values

    func test_onUpdateReadsFinalValuesAfterALaterListenerChangedState() {
        var seen: [[Int]] = []
        let display = HookBinding { seen.append([$0.source.state, $0.other.state]) }
        let service = ViewModelBinding()
        defer { dispose([display, service]) }
        display.watch(sourceSpec)
        display.watch(otherSpec)
        // Registered after the display, so the display hears the source first.
        service.listen(sourceSpec) { [unowned service] in
            service.read(otherSpec).set(service.read(sourceSpec).state * 10)
        }

        display.source.set(1)
        display.source.set(2)

        XCTAssertEqual(seen, [[1, 10], [2, 20]])
    }

    func test_diamondRefreshesItsRootOnceWithTheFinalTotal() {
        let spec = ViewModelSpec<TotalViewModel> { TotalViewModel() }
        var seen: [Int] = []
        let display = HookBinding { seen.append($0.watch(spec).total) }
        defer { dispose([display]) }
        XCTAssertEqual(display.watch(spec).total, 0)

        display.source.set(3)

        XCTAssertEqual(seen, [6])
    }

    func test_changeInATaskStartsAPropagationOfItsOwn() async {
        let display = HookBinding()
        let service = ViewModelBinding()
        defer { dispose([display, service]) }
        display.watch(sourceSpec)
        var task: Task<Void, Never>?
        service.listen(sourceSpec) { [unowned service] in
            let source = service.read(sourceSpec)
            if source.state == 1 { task = Task { source.set(2) } }
        }

        display.source.set(1)
        XCTAssertEqual(display.updates, 1)

        await task?.value
        XCTAssertEqual(display.source.state, 2)
        XCTAssertEqual(display.updates, 2)
    }

    // MARK: - Changes made by a refresh

    func test_changeFromAnotherOnUpdateReachesABindingThatAlreadyRan() {
        var seen: [Int] = []
        let display = HookBinding { seen.append($0.source.state) }
        let clamp = HookBinding { if $0.source.state > 5 { $0.source.set(5) } }
        defer { dispose([display, clamp]) }
        display.watch(sourceSpec)
        clamp.watch(sourceSpec)

        display.source.set(9)

        XCTAssertEqual(seen, [9, 5])
        XCTAssertEqual(clamp.updates, 1)
    }

    func test_changeMadeInsideOnUpdateReachesListenersButDoesNotCallItAgain() {
        let binding = HookBinding(bump)
        defer { dispose([binding]) }
        binding.watch(sourceSpec)
        var states: [Int] = []
        binding.source.listenState { _, current in states.append(current) }

        binding.source.set(1)

        XCTAssertEqual(binding.updates, 1)
        XCTAssertEqual(states, [1, 2])
    }

    func test_longCascadeReachesItsLastBinding() {
        let bindings = cascade(stages: 150)
        defer { dispose(bindings) }

        bindings[0].read(stageSpec(0)).set(7)

        XCTAssertEqual(bindings[0].read(stageSpec(150)).state, 7)
    }

    func test_watchingALongCascadeIsNotCutOff() { watchCascade(passingOn: 0) }

    func test_passingOnMostStepsOfALongCascadeIsNotCutOff() { watchCascade(passingOn: 90) }

    /// The overview refreshes after every stage, and changes the progress for the
    /// display in the first `passedOn` of these refreshes.
    private func watchCascade(passingOn passedOn: Int) {
        let errors = ErrorRecorder()
        ViewModel.initialize(config: ViewModelConfig(onError: { errors.record($0, $1) }))
        let stages = 150
        let progressSpec = stageSpec(stages + 1)
        var finished = 0
        let overview = HookBinding { binding in
            finished = (0...stages).filter { binding.read(stageSpec($0)).state != 0 }.count
            binding.read(progressSpec).set(min(finished, passedOn))
        }
        for stage in 0...stages { overview.watch(stageSpec(stage)) }
        var shown = 0
        let display = HookBinding { shown = $0.read(progressSpec).state }
        display.watch(progressSpec)
        let bindings = cascade(stages: stages)
        defer { dispose(bindings + [overview, display]) }

        overview.read(stageSpec(0)).set(7)

        XCTAssertEqual(finished, stages + 1)
        XCTAssertEqual(shown, passedOn)
        XCTAssertTrue(errors.all.isEmpty)
    }

    // MARK: - Bindings that keep changing each other

    func test_bindingsThatKeepChangingEachOtherStopWithOneReportedError() {
        let errors = ErrorRecorder()
        ViewModel.initialize(config: ViewModelConfig(onError: { errors.record($0, $1) }))
        var shown = 0
        // First, so it refreshes more often than each binding of the loop.
        let display = HookBinding { shown = $0.source.state }
        let loop = (0..<3).map { _ in HookBinding(bump) }
        defer { dispose(loop + [display]) }
        for binding in [display] + loop { binding.watch(sourceSpec) }

        display.source.set(1)

        XCTAssertEqual(errors.all.count, 1)
        XCTAssertTrue(errors.all.first?.error is ViewModelError)
        XCTAssertEqual(errors.all.first?.type, .listener)
        XCTAssertLessThan(display.source.state, 1000)
        XCTAssertEqual(shown, display.source.state)

        // The runtime stays usable once the loop is gone.
        loop.dropFirst().forEach { $0.dispose() }
        let settled = display.source.state
        display.source.set(settled + 1)
        XCTAssertEqual(display.source.state, settled + 2)
        XCTAssertEqual(errors.all.count, 1)
    }

    func test_bindingsThatSettleAfterManyRoundsAreNotCutOff() {
        let bindings = (0..<2).map { _ in
            HookBinding { if $0.source.state > 0 { $0.source.set($0.source.state - 1) } }
        }
        defer { dispose(bindings) }
        for binding in bindings { binding.watch(sourceSpec) }

        // Every round takes one step per binding, so each of them makes 75.
        bindings[0].source.set(150)

        XCTAssertEqual(bindings[0].source.state, 0)
    }

    func test_cuttingOffALoopStillRefreshesTheBindingsOutsideIt() {
        let banner = HookBinding()
        let message = banner.watch(otherSpec)
        // The handler stores the error for a view to show.
        ViewModel.initialize(config: ViewModelConfig(onError: { _, _ in
            MainActor.assumeIsolated { message.set(1) }
        }))
        let loop = (0..<2).map { _ in HookBinding(bump) }
        defer { dispose(loop + [banner]) }
        for binding in loop { binding.watch(sourceSpec) }

        loop[0].source.set(1)

        XCTAssertEqual(message.state, 1)
        XCTAssertEqual(banner.updates, 1)
    }

    // MARK: - Bindings that change while a refresh waits

    func test_bindingDisposedByAListenerIsNotRefreshed() {
        let closed = HookBinding()
        let service = ViewModelBinding()
        defer { dispose([closed, service]) }
        closed.watch(sourceSpec)
        service.listen(sourceSpec) { closed.dispose() }

        service.read(sourceSpec).set(1)

        XCTAssertTrue(closed.isDisposed)
        XCTAssertEqual(closed.updates, 0)
    }

    func test_bindingDisposedWhileARecycleWaitsIsNotRefreshed() {
        let closed = HookBinding()
        let closing = HookBinding { _ in closed.dispose() }
        defer { dispose([closed, closing]) }
        closing.watch(sourceSpec)
        closed.watch(sourceSpec)

        closing.recycle(closing.source)

        XCTAssertEqual(closing.updates, 1)
        XCTAssertEqual(closed.updates, 0)
    }

    func test_bindingPausedByAListenerCatchesUpOnResume() {
        let provider = BasePauseProvider()
        let page = HookBinding()
        let service = ViewModelBinding()
        defer { dispose([page, service]); provider.dispose() }
        page.addPauseProvider(provider)
        page.watch(sourceSpec)
        service.listen(sourceSpec) { provider.pause() }

        service.read(sourceSpec).set(1)
        XCTAssertEqual(page.updates, 0)

        provider.resume()
        XCTAssertEqual(page.updates, 1)
    }

    func test_bindingResumedByAListenerRefreshesOnceWithFinalValues() {
        let provider = BasePauseProvider()
        var seen: [Int] = []
        let page = HookBinding { seen.append($0.other.state) }
        let service = ViewModelBinding()
        defer { dispose([page, service]); provider.dispose() }
        page.addPauseProvider(provider)
        page.watch(sourceSpec)
        page.watch(otherSpec)
        service.listen(sourceSpec) { [unowned service] in
            provider.resume()
            service.read(otherSpec).set(5)
        }

        provider.pause()
        service.read(sourceSpec).set(1)

        XCTAssertEqual(seen, [5])
    }

    /// The page heard the change before it was paused, so it waits for its refresh
    /// already when its other ViewModel is recycled.
    func test_recycleRefreshesABindingThatWasPausedDuringThePropagation() {
        let provider = BasePauseProvider()
        var shown: NumberViewModel?
        let page = HookBinding { shown = $0.watch(otherSpec) }
        let service = ViewModelBinding()
        defer { dispose([page, service]); provider.dispose() }
        page.addPauseProvider(provider)
        page.watch(sourceSpec)
        let old = page.watch(otherSpec)
        service.listen(sourceSpec) { [unowned service] in
            provider.pause()
            service.recycle(old)
        }

        page.source.set(1)

        XCTAssertTrue(page.isPaused)
        XCTAssertEqual(page.updates, 1)
        XCTAssertEqual(shown?.isDisposed, false)
    }

    func test_recycledViewModelCanNotifyInOnUnbind() throws {
        final class NoisyViewModel: ViewModel {
            override func onUnbind(_ arg: InstanceArg, bindingId: String) {
                super.onUnbind(arg, bindingId: bindingId)
                notifyListeners()
            }
        }
        let spec = ViewModelSpec<NoisyViewModel>(key: "refresh-noisy") { NoisyViewModel() }
        var resolved: [Result<NoisyViewModel, Error>] = []
        let page = HookBinding { binding in
            resolved.append(Result { try binding.watchThrowing(spec) })
        }
        defer { dispose([page]) }
        let old = page.watch(spec)

        page.recycle(old)

        XCTAssertEqual(resolved.count, 1)
        XCTAssertFalse(try XCTUnwrap(resolved.first).get() === old)
    }

    // MARK: - Changes made by a constructor

    func test_constructorCanChangeAViewModelThatItsResolverWatches() throws {
        let loader = LoaderFixture()
        var seen: [Int] = []
        let page = HookBinding { binding in
            binding.read(loader.spec)
            seen.append(binding.source.state)
        }
        defer { dispose([page]) }
        page.watch(sourceSpec)

        page.read(loader.spec)

        XCTAssertEqual(loader.built, 1)
        XCTAssertEqual(seen, [1])
    }

    func test_refreshCausedByAConstructorCanCloseTheResolvingBinding() throws {
        let loader = LoaderFixture()
        let page = HookBinding { $0.dispose() }
        page.watch(sourceSpec)
        let keeper = ViewModelBinding()
        defer { dispose([page, keeper]) }
        keeper.watch(sourceSpec)

        XCTAssertThrowsError(try page.watchThrowing(loader.spec)) { error in
            XCTAssertTrue("\(error)".contains("binding is disposed"), "\(error)")
        }

        let retained: LoaderViewModel = try ViewModel.readCached(key: LoaderFixture.key)
        XCTAssertFalse(retained.hasListeners)
        XCTAssertTrue(retained.refHandler.owners.isEmpty)
    }

    func test_refreshCausedByAConstructorCanReleaseTheNewViewModel() throws {
        let loader = LoaderFixture()
        let page = HookBinding { binding in
            guard let new: LoaderViewModel = ViewModel.maybeReadCached(key: LoaderFixture.key) else {
                return XCTFail("The new ViewModel must be cached before the refresh")
            }
            binding.unbind(new)
        }
        defer { dispose([page]) }
        page.watch(sourceSpec)

        let resolved = page.read(loader.spec)

        XCTAssertEqual(loader.built, 1)
        XCTAssertEqual(resolved.refHandler.owners.map(\.id), [page.id])
    }

    func test_refreshCausedByAConstructorCanRecycleTheNewViewModelOnce() throws {
        let loader = LoaderFixture()

        let resolved = try resolveWhileRecycled(loader, times: 1).get()

        XCTAssertEqual(loader.built, 2)
        XCTAssertFalse(resolved.isDisposed)
    }

    func test_refreshCausedByAConstructorCannotRecycleTheNewViewModelForever() {
        let loader = LoaderFixture()

        let result = resolveWhileRecycled(loader, times: 100)

        XCTAssertThrowsError(try result.get()) { error in
            XCTAssertTrue(
                "\(error)".contains("LoaderViewModel was released while it was being resolved"),
                "\(error)"
            )
        }
        XCTAssertEqual(loader.built, 2)
    }

    /// Resolves the loader while another binding recycles it `times` times. The
    /// page stays open, so that it still owns what it got.
    private func resolveWhileRecycled(
        _ loader: LoaderFixture, times: Int
    ) -> Result<LoaderViewModel, Error> {
        let page = ViewModelBinding()
        let other = HookBinding { binding in
            guard loader.built <= times,
                  let new: LoaderViewModel = ViewModel.maybeReadCached(key: LoaderFixture.key)
            else { return }
            binding.recycle(new)
        }
        addTeardownBlock { @MainActor in
            page.dispose()
            other.dispose()
        }
        other.watch(sourceSpec)
        let result = Result { try page.readThrowing(loader.spec) }
        if case .success(let resolved) = result {
            XCTAssertTrue(page.read(loader.spec) === resolved)
        }
        return result
    }

    // MARK: - Helpers

    /// Stage n passes its value on to stage n + 1.
    private func cascade(stages: Int) -> [HookBinding] {
        (0..<stages).map { stage in
            let binding = HookBinding { binding in
                binding.read(stageSpec(stage + 1)).set(binding.read(stageSpec(stage)).state)
            }
            binding.watch(stageSpec(stage))
            return binding
        }
    }

    private func dispose(_ bindings: [ViewModelBinding]) {
        for binding in bindings { binding.dispose() }
    }
}

/// Changes the source while it is constructed, as one that starts loading does.
@MainActor
private final class LoaderViewModel: ViewModel {
    init(source: NumberViewModel) {
        super.init()
        source.set(source.state + 1)
    }
}

@MainActor
private final class LoaderFixture {
    static let key: AnyHashable = "refresh-loader"
    private(set) var built = 0

    lazy var spec = ViewModelSpec<LoaderViewModel>(key: Self.key, aliveForever: true) { [unowned self] in
        built += 1
        guard let source: NumberViewModel = ViewModel.maybeReadCached(key: "refresh-source") else {
            preconditionFailure("The resolver must hold the source")
        }
        return LoaderViewModel(source: source)
    }
}
