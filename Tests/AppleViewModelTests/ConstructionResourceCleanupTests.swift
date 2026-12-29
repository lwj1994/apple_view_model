import Foundation
import XCTest
@testable import AppleViewModel

private enum ConstructionResourceError: Error, Equatable {
    case failed
}

/// A synchronous resource whose subscriptions survive the subscriber unless
/// their explicit cancellation closure runs (like a notification observer).
@MainActor
private final class ConstructionEventSource {
    private var listeners: [UUID: () -> Void] = [:]

    func subscribe(_ listener: @escaping () -> Void) -> () -> Void {
        let id = UUID()
        listeners[id] = listener
        return { [weak self] in _ = self?.listeners.removeValue(forKey: id) }
    }

    func emit() {
        for listener in Array(listeners.values) { listener() }
    }
}

@MainActor
private final class FailedResourceConstructionViewModel: ViewModel {
    init(
        source: ConstructionEventSource,
        onEvent: @escaping () -> Void,
        onCleanup: @escaping () -> Void
    ) throws {
        super.init()
        addDispose(source.subscribe(onEvent))
        addDispose(onCleanup)
        throw ConstructionResourceError.failed
    }
}

@MainActor
private final class ConstructionResourceViewModel: ViewModel {
    init(onCleanup: @escaping () -> Void) {
        super.init()
        addDispose(onCleanup)
    }
}

@MainActor
private final class FailedSelfCleaningViewModel: ViewModel {
    private(set) static weak var last: FailedSelfCleaningViewModel?
    private let stop: () -> Void

    init(stop: @escaping () -> Void) throws {
        self.stop = stop
        super.init()
        Self.last = self
        addDispose { [weak self] in self?.stop() }
        throw ConstructionResourceError.failed
    }
}

@MainActor
private final class FailedResourceParentViewModel: ViewModel {
    init(
        childSpec: ViewModelSpec<ConstructionResourceViewModel>,
        onCleanup: @escaping () -> Void
    ) throws {
        super.init()
        addDispose(onCleanup)
        _ = try viewModelBinding.readThrowing(childSpec)
        throw ConstructionResourceError.failed
    }
}

@MainActor
final class ConstructionResourceCleanupTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TestEnv.reset()
    }

    func test_failedInitializerCancelsItsSubscriptionBeforeTheErrorEscapes() {
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        let source = ConstructionEventSource()
        var received = 0
        var cleanups = 0
        let spec = ViewModelSpec<FailedResourceConstructionViewModel>(
            throwingBuilder: {
                try FailedResourceConstructionViewModel(
                    source: source,
                    onEvent: { received += 1 },
                    onCleanup: { cleanups += 1 }
                )
            }
        )

        XCTAssertThrowsError(try binding.readThrowing(spec)) { error in
            XCTAssertEqual(error as? ConstructionResourceError, .failed)
        }
        XCTAssertEqual(cleanups, 1)
        source.emit()
        XCTAssertEqual(received, 0)

        binding.dispose()
        ViewModel.reset()
        XCTAssertEqual(cleanups, 1)
    }

    func test_successfulConstructionRetainsCleanupUntilNormalDisposal() {
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        var cleanups = 0
        let spec = ViewModelSpec<ConstructionResourceViewModel> {
            ConstructionResourceViewModel(onCleanup: { cleanups += 1 })
        }
        let value = binding.read(spec)

        XCTAssertFalse(value.isDisposed)
        XCTAssertEqual(cleanups, 0)
        binding.dispose()
        binding.dispose()
        ViewModel.reset()
        XCTAssertTrue(value.isDisposed)
        XCTAssertEqual(cleanups, 1)
    }

    func test_failedParentCleansItsOwnResourcesAndCommittedChildExactlyOnce() {
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        var parentCleanups = 0
        var childCleanups = 0
        let childSpec = ViewModelSpec<ConstructionResourceViewModel> {
            ConstructionResourceViewModel(onCleanup: { childCleanups += 1 })
        }
        let parentSpec = ViewModelSpec<FailedResourceParentViewModel>(
            throwingBuilder: {
                try FailedResourceParentViewModel(
                    childSpec: childSpec,
                    onCleanup: { parentCleanups += 1 }
                )
            }
        )

        XCTAssertThrowsError(try binding.readThrowing(parentSpec)) { error in
            XCTAssertEqual(error as? ConstructionResourceError, .failed)
        }
        XCTAssertEqual(parentCleanups, 1)
        XCTAssertEqual(childCleanups, 1)

        binding.dispose()
        ViewModel.reset()
        XCTAssertEqual(parentCleanups, 1)
        XCTAssertEqual(childCleanups, 1)
    }

    func test_cleanupRunsWhileTheDependenciesThatItUsesStillExist() {
        for (fails, registersFirst) in [(true, true), (true, false), (false, true), (false, false)] {
            let binding = ViewModelBinding()
            var child: ConstructionResourceViewModel?
            var childWasDisposed: Bool?
            var taskWasCancelled: Bool?
            let spec = ViewModelSpec<CounterViewModel>(throwingBuilder: {
                let parent = CounterViewModel()
                var task: Task<Void, Never>?
                let cleanUp = {
                    childWasDisposed = child?.isDisposed
                    taskWasCancelled = task?.isCancelled
                }
                if registersFirst { parent.addDispose(cleanUp) }
                child = parent.viewModelBinding.read(
                    ViewModelSpec<ConstructionResourceViewModel> { ConstructionResourceViewModel(onCleanup: {}) }
                )
                task = parent.taskScope.task { try? await Task.sleep(for: .seconds(60)) }
                if !registersFirst { parent.addDispose(cleanUp) }
                if fails { throw ConstructionResourceError.failed }
                return parent
            })

            XCTAssertEqual((try? binding.readThrowing(spec)) == nil, fails)
            binding.dispose()

            let context = "fails: \(fails), registers first: \(registersFirst)"
            XCTAssertEqual(childWasDisposed, false, context)
            XCTAssertEqual(taskWasCancelled, true, context)
            XCTAssertEqual(child?.isDisposed, true, context)
        }
    }

    func test_cleanupCanUseAViewModelWhoseInitializerThrew() {
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        var stops = 0
        let spec = ViewModelSpec<FailedSelfCleaningViewModel>(throwingBuilder: {
            try FailedSelfCleaningViewModel(stop: { stops += 1 })
        })

        XCTAssertThrowsError(try binding.readThrowing(spec))

        XCTAssertEqual(stops, 1)
        XCTAssertNil(FailedSelfCleaningViewModel.last)
    }

    func test_viewModelThatListensToItselfIsReleasedAfterItsBuilderFailed() {
        let listens: [(CounterStateViewModel) -> Void] = [
            { viewModel in viewModel.listen { viewModel.inc() } },
            { viewModel in viewModel.listenState { _, _ in viewModel.inc() } }
        ]
        for (index, listen) in listens.enumerated() {
            for fails in [true, false] {
                weak var released: CounterStateViewModel?
                do {
                    let binding = ViewModelBinding()
                    defer { binding.dispose() }
                    _ = try? binding.readThrowing(ViewModelSpec<CounterStateViewModel>(throwingBuilder: {
                        let viewModel = CounterStateViewModel()
                        released = viewModel
                        listen(viewModel)
                        if fails { throw ConstructionResourceError.failed }
                        return viewModel
                    }))
                }
                XCTAssertNil(released, "listen \(index), fails: \(fails)")
            }
        }
    }

    func test_controllerCreatedByABuilderRunsItsCleanupOnlyIfTheBuilderFails() {
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        for fails in [true, false] {
            var cleanups = 0
            var controller: AutoDisposeController?
            let spec = ViewModelSpec<ConstructionResourceViewModel>(
                key: AnyHashable(fails),
                throwingBuilder: {
                    controller = AutoDisposeController()
                    controller?.addDispose { cleanups += 1 }
                    if fails { throw ConstructionResourceError.failed }
                    return ConstructionResourceViewModel(onCleanup: {})
                }
            )

            XCTAssertEqual((try? binding.readThrowing(spec)) == nil, fails)

            XCTAssertEqual(cleanups, fails ? 1 : 0)
            controller?.dispose()
            XCTAssertEqual(cleanups, 1)
        }
    }

    func test_controllerCanBeUsedAgainAfterDispose() {
        let controller = AutoDisposeController()
        var events: [String] = []
        controller.addDispose {
            events.append("first")
            controller.dispose()
            controller.addDispose { events.append("later") }
        }
        controller.addDispose { events.append("second") }

        controller.dispose()
        XCTAssertEqual(events, ["first", "second"])

        controller.dispose()
        controller.dispose()
        XCTAssertEqual(events, ["first", "second", "later"])
    }

    func test_rollbackAfterUntrackedDisposalDoesNotRepeatCleanup() {
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        var cleanups = 0
        let spec = ViewModelSpec<ConstructionResourceViewModel>(
            key: "reset-during-resource-construction",
            throwingBuilder: {
                ViewModel.reset()
                return ConstructionResourceViewModel(onCleanup: { cleanups += 1 })
            }
        )

        XCTAssertThrowsError(try binding.readThrowing(spec)) { error in
            XCTAssertTrue(error is ViewModelError)
        }
        XCTAssertEqual(cleanups, 1)

        binding.dispose()
        ViewModel.reset()
        XCTAssertEqual(cleanups, 1)
    }
}
