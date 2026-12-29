import XCTest
@testable import AppleViewModel

/// Keep an in-flight next() under test control. Like a continuation that has
/// already resumed, its value can finish returning after the consumer is
/// cancelled; cancellation cannot withdraw the producer's result.
@MainActor
private final class InFlightPauseProvider: ViewModelBindingPauseProvider {
    var onFirstWait: ((Int) -> Void)?
    private var nextSubscription = 0
    private var started: Set<Int> = []
    private var pending: [Int: CheckedContinuation<Bool?, Never>] = [:]
    private var disposed = false

    var pauseStateChanges: AsyncStream<Bool> {
        let subscription = nextSubscription
        nextSubscription += 1
        return AsyncStream(unfolding: { [weak self] in
            await self?.nextValue(for: subscription)
        })
    }

    func complete(_ value: Bool, subscription: Int) {
        guard let continuation = pending.removeValue(forKey: subscription) else {
            XCTFail("The subscription must be awaiting a value before it can complete")
            return
        }
        continuation.resume(returning: value)
    }

    func dispose() {
        disposed = true
        let waiting = Array(pending.values)
        pending.removeAll()
        for continuation in waiting { continuation.resume(returning: nil) }
    }

    private func nextValue(for subscription: Int) async -> Bool? {
        guard !disposed else { return nil }
        return await withCheckedContinuation { continuation in
            pending[subscription] = continuation
            if started.insert(subscription).inserted {
                onFirstWait?(subscription)
            }
        }
    }
}

@MainActor
final class PauseProviderRegressionTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TestEnv.reset()
    }

    func test_removedProviderCannotRestorePauseFromAnInFlightEvent() async {
        let provider = InFlightPauseProvider()
        let waiting = expectation(description: "The provider's first next() is suspended")
        provider.onFirstWait = { _ in waiting.fulfill() }
        var pauses = 0
        var resumes = 0
        let controller = PauseAwareController(
            onPause: { pauses += 1 },
            onResume: { resumes += 1 }
        )
        defer {
            controller.dispose()
            provider.dispose()
        }
        controller.addProvider(provider)
        await fulfillment(of: [waiting], timeout: 2)

        provider.complete(true, subscription: 0)
        controller.removeProvider(provider)
        await settleEvents()

        XCTAssertFalse(controller.isPaused)
        XCTAssertEqual(pauses, 0, "Removing a provider invalidates its already-delivered event")
        XCTAssertEqual(resumes, 0)
    }

    func test_readdingSameProviderDoesNotReviveItsPreviousSubscription() async {
        let provider = InFlightPauseProvider()
        let firstWaiting = expectation(description: "The original subscription is waiting")
        let secondWaiting = expectation(description: "The replacement subscription is waiting")
        provider.onFirstWait = { subscription in
            if subscription == 0 { firstWaiting.fulfill() }
            if subscription == 1 { secondWaiting.fulfill() }
        }
        var pauses = 0
        var resumes = 0
        let controller = PauseAwareController(
            onPause: { pauses += 1 },
            onResume: { resumes += 1 }
        )
        defer {
            controller.dispose()
            provider.dispose()
        }
        controller.addProvider(provider)
        await fulfillment(of: [firstWaiting], timeout: 2)

        provider.complete(true, subscription: 0)
        controller.removeProvider(provider)
        controller.addProvider(provider)
        await fulfillment(of: [secondWaiting], timeout: 2)
        await settleEvents()

        XCTAssertFalse(controller.isPaused, "Provider identity must not authorize an older subscription")
        XCTAssertEqual(pauses, 0)
        provider.complete(true, subscription: 1)
        await settleEvents()
        XCTAssertTrue(controller.isPaused)
        XCTAssertEqual(pauses, 1)
        provider.complete(false, subscription: 1)
        await settleEvents()
        XCTAssertFalse(controller.isPaused)
        XCTAssertEqual(resumes, 1)
    }

    func test_removingLastPausedProviderFlushesOneMissedUpdate() async {
        let firstProvider = BasePauseProvider()
        let secondProvider = BasePauseProvider()
        let binding = HostedViewModelBinding()
        defer {
            binding.dispose()
            firstProvider.dispose()
            secondProvider.dispose()
        }
        var refreshes = 0
        binding.refresh = { refreshes += 1 }
        binding.addPauseProvider(firstProvider)
        binding.addPauseProvider(secondProvider)
        let spec = ViewModelSpec<CounterViewModel> { CounterViewModel() }
        let viewModel = binding.watch(spec)
        firstProvider.pause()
        secondProvider.pause()
        await settleEvents()

        viewModel.increment()
        viewModel.increment()
        XCTAssertTrue(binding.isPaused)
        XCTAssertEqual(refreshes, 0)
        binding.removePauseProvider(firstProvider)
        XCTAssertTrue(binding.isPaused, "The other provider still requests a pause")
        XCTAssertEqual(refreshes, 0)

        binding.removePauseProvider(secondProvider)

        XCTAssertFalse(binding.isPaused)
        XCTAssertEqual(refreshes, 1)
        viewModel.increment()
        XCTAssertEqual(refreshes, 2, "Normal watch delivery resumes immediately")
    }

    func test_disposingOneBindingKeepsSharedProviderWorkingForTheOther() async {
        let provider = BasePauseProvider()
        let first = HostedViewModelBinding()
        let second = HostedViewModelBinding()
        defer {
            first.dispose()
            second.dispose()
            provider.dispose()
        }
        var firstRefreshes = 0
        var secondRefreshes = 0
        first.refresh = { firstRefreshes += 1 }
        second.refresh = { secondRefreshes += 1 }
        first.addPauseProvider(provider)
        second.addPauseProvider(provider)
        let spec = ViewModelSpec<CounterViewModel>(key: "shared-pause-provider") {
            CounterViewModel()
        }
        let viewModel = first.watch(spec)
        XCTAssertTrue(second.watch(spec) === viewModel)
        provider.pause()
        await settleEvents()
        viewModel.increment()
        XCTAssertEqual(firstRefreshes, 0)
        XCTAssertEqual(secondRefreshes, 0)

        first.dispose()
        provider.resume()
        await settleEvents()

        XCTAssertFalse(second.isPaused)
        XCTAssertFalse(viewModel.isDisposed)
        XCTAssertEqual(firstRefreshes, 0)
        XCTAssertEqual(secondRefreshes, 1)
        viewModel.increment()
        XCTAssertEqual(secondRefreshes, 2)
    }

    func test_pauseAndResumeTakeEffectBeforeTheyReturn() {
        let provider = BasePauseProvider()
        let binding = HostedViewModelBinding()
        defer {
            binding.dispose()
            provider.dispose()
        }
        var refreshes = 0
        binding.refresh = { refreshes += 1 }
        binding.addPauseProvider(provider)
        let viewModel = binding.watch(ViewModelSpec<CounterViewModel> { CounterViewModel() })

        provider.pause()
        XCTAssertTrue(binding.isPaused)
        viewModel.increment()
        XCTAssertEqual(refreshes, 0)

        // An app can be suspended or shown right after this returns.
        provider.resume()
        XCTAssertFalse(binding.isPaused)
        XCTAssertEqual(refreshes, 1)

        // A pause without changes has nothing to catch up on.
        provider.pause()
        provider.resume()
        XCTAssertEqual(refreshes, 1)
    }

    func test_providerPausesOnlyBindingsThatStillUseIt() {
        let provider = BasePauseProvider()
        let kept = ViewModelBinding()
        let removed = ViewModelBinding()
        let closed = ViewModelBinding()
        defer {
            kept.dispose()
            removed.dispose()
            closed.dispose()
            provider.dispose()
        }
        for binding in [kept, removed, closed] { binding.addPauseProvider(provider) }
        kept.addPauseProvider(provider)
        removed.removePauseProvider(provider)
        closed.dispose()

        provider.pause()

        XCTAssertEqual([kept, removed, closed].map(\.isPaused), [true, false, false])
        // Adding it again starts with the next change, as for any other provider.
        removed.addPauseProvider(provider)
        XCTAssertFalse(removed.isPaused)
        provider.pause()
        XCTAssertTrue(removed.isPaused)

        // A disposed provider says nothing more, also to a binding that adds it now.
        provider.dispose()
        provider.resume()
        XCTAssertTrue(kept.isPaused)
        let late = ViewModelBinding()
        defer { late.dispose() }
        late.addPauseProvider(provider)
        provider.pause()
        XCTAssertFalse(late.isPaused)
    }

    func test_recycleRefreshesAPausedBindingAtOnce() {
        let provider = BasePauseProvider()
        let owner = ViewModelBinding()
        let binding = HostedViewModelBinding()
        defer {
            binding.dispose()
            owner.dispose()
            provider.dispose()
        }
        var refreshes = 0
        binding.refresh = { refreshes += 1 }
        binding.addPauseProvider(provider)
        let spec = ViewModelSpec<CounterViewModel>(key: "recycled-while-paused") { CounterViewModel() }
        let viewModel = binding.watch(spec)
        provider.pause()

        // It still shows the ViewModel that is disposed now.
        owner.recycle(viewModel)
        XCTAssertEqual(refreshes, 1)

        provider.resume()
        XCTAssertEqual(refreshes, 1, "Nothing was missed")
    }

    func test_bindingCanStartPaused() {
        final class HiddenBinding: ViewModelBinding {
            let visibility = BasePauseProvider()
            private(set) var pausedInHooks: [Bool] = []
            private(set) var updates = 0
            override func makePauseController() -> PauseAwareController {
                let controller = super.makePauseController()
                controller.addProvider(visibility)
                visibility.pause()
                return controller
            }
            override func onPause() {
                super.onPause()
                pausedInHooks.append(isPaused)
            }
            override func onResume() {
                super.onResume()
                pausedInHooks.append(isPaused)
            }
            override func onUpdate() {
                super.onUpdate()
                updates += 1
            }
        }
        let binding = HiddenBinding()
        defer {
            binding.dispose()
            binding.visibility.dispose()
        }
        let viewModel = binding.watch(ViewModelSpec<CounterViewModel> { CounterViewModel() })

        viewModel.increment()
        XCTAssertTrue(binding.isPaused)
        XCTAssertEqual(binding.updates, 0)

        binding.visibility.resume()
        XCTAssertEqual(binding.updates, 1)
        XCTAssertEqual(binding.pausedInHooks, [true, false])
    }

    func test_resumingWhileBindingsPauseLeavesAllOfThemResumed() {
        final class ResumingBinding: ViewModelBinding {
            let provider: BasePauseProvider
            init(provider: BasePauseProvider) {
                self.provider = provider
                super.init()
                addPauseProvider(provider)
            }
            override func onPause() {
                super.onPause()
                provider.resume()
            }
        }
        let provider = BasePauseProvider()
        let resuming = ResumingBinding(provider: provider)
        let other = ViewModelBinding()
        defer {
            resuming.dispose()
            other.dispose()
            provider.dispose()
        }
        other.addPauseProvider(provider)

        provider.pause()

        XCTAssertFalse(resuming.isPaused)
        XCTAssertFalse(other.isPaused)
    }

    func test_streamsOfAProviderReportItsChanges() async {
        let provider = BasePauseProvider()
        let received = expectation(description: "Both changes arrive")
        received.expectedFulfillmentCount = 2
        let stream = provider.pauseStateChanges
        var values: [Bool] = []
        let consumer = Task { @MainActor in
            for await value in stream {
                values.append(value)
                received.fulfill()
            }
        }
        defer {
            consumer.cancel()
            provider.dispose()
        }

        provider.pause()
        provider.resume()
        await fulfillment(of: [received], timeout: 2)

        XCTAssertEqual(values, [true, false])
    }

    func test_newStreamFromDisposedProviderFinishesImmediately() async {
        let provider = BasePauseProvider()
        provider.dispose()
        let stream = provider.pauseStateChanges
        let finished = expectation(description: "A disposed provider's new stream finishes")
        var values: [Bool] = []
        let consumer = Task { @MainActor in
            for await value in stream { values.append(value) }
            finished.fulfill()
        }
        defer { consumer.cancel() }

        await fulfillment(of: [finished], timeout: 2)

        XCTAssertTrue(values.isEmpty)
    }

    private func settleEvents() async {
        for _ in 0..<3 {
            try? await Task.sleep(nanoseconds: 5_000_000)
            await Task.yield()
        }
    }
}
