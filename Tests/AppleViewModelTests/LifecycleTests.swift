import XCTest
@testable import AppleViewModel

@MainActor
final class LifecycleTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TestEnv.reset()
    }

    func test_instance_lifecycle_order_on_watch_and_dispose() {
        let spec = ViewModelSpec<CounterViewModel>(key: "lc") { CounterViewModel() }
        let b = ViewModelBinding()
        let vm = b.watch(spec)

        XCTAssertEqual(vm.onCreateCalls, 1)
        XCTAssertEqual(vm.onBindCalls, 1)
        XCTAssertEqual(vm.onUnbindCalls, 0)
        XCTAssertEqual(vm.onDisposeCalls, 0)

        b.dispose()

        XCTAssertEqual(vm.onUnbindCalls, 1)
        XCTAssertEqual(vm.onDisposeCalls, 1)
    }

    func test_global_ViewModelLifecycle_hook_fires_in_order() {
        final class Recorder: ViewModelLifecycle {
            var log: [String] = []
            func onCreate(_ vm: ViewModel, arg: InstanceArg) {
                log.append("create:\(type(of: vm))")
            }
            func onBind(_ vm: ViewModel, arg: InstanceArg, bindingId: String) {
                log.append("bind")
            }
            func onUnbind(_ vm: ViewModel, arg: InstanceArg, bindingId: String) {
                log.append("unbind")
            }
            func onDispose(_ vm: ViewModel, arg: InstanceArg) {
                log.append("dispose")
            }
        }

        let recorder = Recorder()
        let remove = ViewModel.addLifecycle(recorder)
        defer { remove() }

        let spec = ViewModelSpec<CounterViewModel>(key: "lc-global") { CounterViewModel() }
        let b = ViewModelBinding()
        _ = b.watch(spec)
        b.dispose()

        XCTAssertEqual(
            recorder.log,
            ["create:CounterViewModel", "bind", "unbind", "dispose"]
        )
    }

    /// Counts `onCreate` calls and runs `hook` for each of them.
    private final class CreationObserver: ViewModelLifecycle {
        var hook: () -> Void = {}
        private(set) var calls = 0

        func onCreate(_ viewModel: ViewModel, arg: InstanceArg) {
            calls += 1
            hook()
        }
    }

    private func createOneViewModel() {
        let binding = ViewModelBinding()
        binding.read(ViewModelSpec<CounterViewModel> { CounterViewModel() })
        binding.dispose()
    }

    func test_observerCanAddAndRemoveObserversWhileItIsCalled() {
        let first = CreationObserver()
        let removed = CreationObserver()
        let last = CreationObserver()
        let added = CreationObserver()
        let removeFirst = ViewModel.addLifecycle(first)
        let removeSecond = ViewModel.addLifecycle(removed)
        ViewModel.addLifecycle(last)
        first.hook = {
            removeFirst()
            removeSecond()
            ViewModel.addLifecycle(added)
        }

        createOneViewModel()
        XCTAssertEqual([first, removed, last, added].map(\.calls), [1, 0, 1, 0])

        createOneViewModel()
        XCTAssertEqual([first, removed, last, added].map(\.calls), [1, 0, 2, 1])
    }

    func test_removerOfAnObserverRemovesOnlyItsOwnRegistration() {
        let observer = CreationObserver()
        let remove = ViewModel.addLifecycle(observer)
        ViewModel.addLifecycle(observer)
        ViewModel.addLifecycle(observer)

        remove()
        remove()
        createOneViewModel()
        XCTAssertEqual(observer.calls, 2)

        // Naming the observer removes every registration of it.
        ViewModel.removeLifecycle(observer)
        createOneViewModel()
        XCTAssertEqual(observer.calls, 2)
    }

    func test_objectThatABuilderReturnsForTwoKeysIsDisposedOnce() {
        final class SharedViewModel: ViewModel {
            private(set) var disposals = 0
            override func dispose() { disposals += 1 }
        }
        var object: SharedViewModel?
        let spec = ViewModelSpecWithArg<SharedViewModel, Int>(
            builder: { _ in
                let shared = object ?? SharedViewModel()
                object = shared
                return shared
            },
            key: { AnyHashable($0) }
        )
        let first = ViewModelBinding()
        let second = ViewModelBinding()
        let shared = first.read(spec(1))
        XCTAssertTrue(second.read(spec(2)) === shared)

        first.dispose()
        XCTAssertTrue(shared.isDisposed)
        second.dispose()

        XCTAssertEqual(shared.disposals, 1)
    }

    func test_shared_instance_counts_bind_and_unbind_per_binding() {
        let spec = ViewModelSpec<CounterViewModel>(key: "shared-lc") { CounterViewModel() }
        let b1 = ViewModelBinding()
        let b2 = ViewModelBinding()

        let vm = b1.watch(spec)
        _ = b2.watch(spec)
        // First build: one onCreate + two onBind (one per binding).
        XCTAssertEqual(vm.onCreateCalls, 1)
        XCTAssertEqual(vm.onBindCalls, 2)

        b1.dispose()
        XCTAssertEqual(vm.onUnbindCalls, 1)
        XCTAssertFalse(vm.isDisposed)

        b2.dispose()
        XCTAssertEqual(vm.onUnbindCalls, 2)
        XCTAssertEqual(vm.onDisposeCalls, 1)
    }
}
