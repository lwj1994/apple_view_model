import XCTest
@testable import AppleViewModel

@MainActor
private class NumberViewModel: StateViewModel<Int> {
    init() { super.init(state: 0, equals: ==) }
    func set(_ value: Int) { setState(value) }
}

/// Still changes while it is being disposed, as a player that stops does.
@MainActor
private final class PlayerViewModel: NumberViewModel {
    override func onUnbind(_ arg: InstanceArg, bindingId: String) {
        super.onUnbind(arg, bindingId: bindingId)
        set(-1)
    }
}

/// Runs a hook as soon as a binding owns it.
@MainActor
private final class HookedNumberViewModel: NumberViewModel {
    private let hook: (NumberViewModel) -> Void
    init(_ hook: @escaping (NumberViewModel) -> Void) {
        self.hook = hook
        super.init()
    }
    override func onBind(_ arg: InstanceArg, bindingId: String) {
        super.onBind(arg, bindingId: bindingId)
        hook(self)
    }
}

/// Listens to a child from its constructor.
@MainActor
private final class ListeningParentViewModel: ViewModel {
    private let childSpec: ViewModelSpec<NumberViewModel>
    private(set) var events: [Int] = []

    init(childSpec: ViewModelSpec<NumberViewModel>) {
        self.childSpec = childSpec
        super.init()
        viewModelBinding.listenState(childSpec) { [weak self] _, current in
            self?.events.append(current)
        }
    }

    var child: NumberViewModel { viewModelBinding.read(childSpec) }
}

@MainActor
private final class HookBinding: ViewModelBinding {
    var hook: () -> Void = {}
    private(set) var updates = 0

    override func onUpdate() {
        super.onUpdate()
        updates += 1
        hook()
    }
}

/// `listen*` registrations of a binding across `recycle`, `unbind`, and `reset`.
@MainActor
final class SubscriptionContinuationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TestEnv.reset()
    }

    private func numberSpec(key: AnyHashable? = "continued") -> ViewModelSpec<NumberViewModel> {
        ViewModelSpec(key: key) { NumberViewModel() }
    }

    func test_everyListenerFollowsTheReplacementOfAKeyedInstance() {
        verifyEveryListenerFollows(numberSpec())
    }

    func test_everyListenerFollowsTheReplacementOfAnUnkeyedInstance() {
        verifyEveryListenerFollows(numberSpec(key: nil))
    }

    private func verifyEveryListenerFollows(
        _ spec: ViewModelSpec<NumberViewModel>, line: UInt = #line
    ) {
        struct Parity { let isOdd: Bool }
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        var notifications = 0
        var states: [[Int]] = []
        var selected: [[Bool]] = []
        var compared: [[Bool]] = []
        binding.listen(spec) { notifications += 1 }
        binding.listenState(spec) { previous, current in states.append([previous, current]) }
        binding.listenStateSelect(spec, selector: { $0 % 2 != 0 }) { previous, current in
            selected.append([previous, current])
        }
        binding.listenStateSelect(
            spec,
            selector: { Parity(isOdd: $0 % 2 != 0) },
            equals: { $0.isOdd == $1.isOdd },
            onChanged: { compared.append([$0.isOdd, $1.isOdd]) }
        )
        let old = binding.read(spec)
        old.set(1)

        binding.recycle(old)
        binding.read(spec).set(3)
        // The old generation is gone, and resolving again adds nothing.
        old.set(5)
        binding.read(spec).set(4)

        XCTAssertEqual(notifications, 3, line: line)
        XCTAssertEqual(states, [[0, 1], [0, 3], [3, 4]], line: line)
        XCTAssertEqual(selected, [[false, true], [false, true], [true, false]], line: line)
        XCTAssertEqual(compared, selected, line: line)
    }

    func test_listenerFollowsAReplacementThatACachedLookupResolves() throws {
        let spec = numberSpec()
        let binding = ViewModelBinding()
        let other = ViewModelBinding()
        defer { binding.dispose(); other.dispose() }
        var states: [Int] = []
        binding.listenState(spec) { _, current in states.append(current) }

        binding.recycle(binding.read(spec))
        // The other owner creates the replacement; this one only looks it up.
        let replacement = other.read(spec)
        replacement.set(1)
        XCTAssertEqual(states, [], "This binding has not resolved the replacement yet")
        let found: NumberViewModel = try binding.readCached(key: "continued")
        XCTAssertTrue(found === replacement)
        replacement.set(2)

        XCTAssertEqual(states, [2])
    }

    func test_listenerFollowsAReplacementThatATagBatchResolves() throws {
        let spec = ViewModelSpec<NumberViewModel>(key: "continued", tag: "numbers") { NumberViewModel() }
        let binding = ViewModelBinding()
        let other = ViewModelBinding()
        defer { binding.dispose(); other.dispose() }
        var states: [Int] = []
        binding.listenState(spec) { _, current in states.append(current) }

        binding.recycle(binding.read(spec))
        other.read(spec)
        let batch: [NumberViewModel] = try binding.readCachesByTagThrowing("numbers")
        batch.forEach { $0.set(1) }

        XCTAssertEqual(states, [1])
    }

    func test_listenersKeepToTheirOwnInstanceOfAType() {
        let spec = ViewModelSpecWithArg<NumberViewModel, Int>(
            builder: { _ in NumberViewModel() },
            key: { "continued-\($0)" }
        )
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        var events: [[Int]] = []
        for id in [1, 2] {
            binding.listenState(spec(id)) { _, current in events.append([id, current]) }
        }

        binding.recycle(binding.read(spec(2)))
        binding.read(spec(2)).set(5)
        binding.read(spec(1)).set(6)

        XCTAssertEqual(events, [[2, 5], [1, 6]])
    }

    func test_listenerKeepsToItsTypeWhenAnotherTypeUsesTheSameKey() {
        let spec = numberSpec()
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        var states: [Int] = []
        binding.listenState(spec) { _, current in states.append(current) }
        binding.recycle(binding.read(spec))

        // The type is part of the identity, so this is another instance.
        let other = binding.read(ViewModelSpec<StateViewModel<Int>>(key: "continued") { NumberViewModel() })
        other.setState(10)
        XCTAssertEqual(states, [])

        binding.read(spec).set(1)
        XCTAssertEqual(states, [1])
    }

    func test_bindingThatOnlyListensCanFollowARecycleFromOnUpdate() {
        let spec = numberSpec()
        let owner = ViewModelBinding()
        let service = HookBinding()
        defer { owner.dispose(); service.dispose() }
        var states: [Int] = []
        service.listenState(spec) { _, current in states.append(current) }
        service.hook = { [unowned service] in _ = service.read(spec) }

        owner.recycle(owner.read(spec))
        owner.read(spec).set(1)

        XCTAssertEqual(states, [1])
    }

    func test_parentKeepsListeningAfterItsChildIsRecycled() {
        let childSpec = numberSpec()
        let owner = ViewModelBinding()
        defer { owner.dispose() }
        let parent = owner.read(ViewModelSpec { ListeningParentViewModel(childSpec: childSpec) })
        parent.child.set(1)

        owner.recycle(parent.child)
        parent.child.set(2)

        XCTAssertEqual(parent.events, [1, 2])
    }

    func test_listenerFollowsAReplacementResolvedDuringTheRecycle() {
        let childSpec = ViewModelSpec<NumberViewModel>(key: "continued") { PlayerViewModel() }
        // The parent holds the number first, so it hears the recycle first. Its
        // notification makes the owner resolve the replacement while the owner is
        // still attached to the recycled number.
        let parentSpec = ViewModelSpec { ListeningParentViewModel(childSpec: childSpec) }
        let owner = ViewModelBinding()
        defer { owner.dispose() }
        var states: [Int] = []
        var recycled: NumberViewModel?
        owner.listen(parentSpec) { [unowned owner] in
            owner.read(childSpec).set(5)
            // The listener has moved on, although the old number still changes.
            recycled?.set(7)
        }
        owner.listenState(childSpec) { _, current in states.append(current) }
        let old = owner.read(childSpec)
        recycled = old

        owner.recycle(old)
        let replacement = owner.read(childSpec)
        XCTAssertFalse(replacement === old)
        // The first value is what the old number said while it stopped.
        XCTAssertEqual(states, [-1, 5])

        replacement.set(6)
        XCTAssertEqual(states, [-1, 5, 6])
    }

    func test_listenerWaitsOnWhenAHookReleasesTheReplacement() {
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        var releases = false
        var states: [Int] = []
        let spec = ViewModelSpec<NumberViewModel>(key: "continued") {
            HookedNumberViewModel { [unowned binding] in if releases { binding.unbind($0) } }
        }
        binding.listenState(spec) { _, current in states.append(current) }
        binding.recycle(binding.read(spec))

        releases = true
        XCTAssertThrowsError(try binding.readThrowing(spec))
        releases = false
        binding.read(spec).set(1)

        XCTAssertEqual(states, [1])
    }

    func test_unbindEndsAListener() {
        let spec = ViewModelSpec<NumberViewModel>(key: "continued", aliveForever: true) { NumberViewModel() }
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        var ended = 0
        var current = 0
        binding.listen(spec) { ended += 1 }

        let number = binding.read(spec)
        binding.unbind(number)
        XCTAssertTrue(binding.read(spec) === number)
        number.set(1)
        XCTAssertEqual(ended, 0)

        // Only what the unbound registration belonged to has ended.
        binding.listen(spec) { current += 1 }
        number.set(2)
        XCTAssertEqual(current, 1)
        XCTAssertEqual(ended, 0)
    }

    func test_resetEndsAListenerAlsoWhileItWaitsForAReplacement() {
        let spec = numberSpec()
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        var notifications = 0

        binding.listen(spec) { notifications += 1 }
        ViewModel.reset()
        binding.read(spec).set(1)
        XCTAssertEqual(notifications, 0)

        binding.listen(spec) { notifications += 1 }
        binding.recycle(binding.read(spec))
        ViewModel.reset()
        binding.read(spec).set(1)
        XCTAssertEqual(notifications, 0)

        // A registration made after the reset works as usual.
        binding.listen(spec) { notifications += 1 }
        binding.read(spec).set(2)
        XCTAssertEqual(notifications, 1)
    }

    func test_disposedBindingHearsNothingOfTheDisposalOfItsViewModels() {
        let spec = ViewModelSpec<NumberViewModel> { PlayerViewModel() }
        let binding = HookBinding()
        var states: [Int] = []
        binding.watch(spec)
        binding.listenState(spec) { _, current in states.append(current) }

        binding.dispose()

        XCTAssertEqual(states, [])
        XCTAssertEqual(binding.updates, 0)
    }

    func test_resetDoesNotRefreshABindingThatIsStillAlive() {
        let binding = HookBinding()
        defer { binding.dispose() }
        binding.watch(numberSpec())

        ViewModel.reset()

        XCTAssertEqual(binding.updates, 0)
    }
}
