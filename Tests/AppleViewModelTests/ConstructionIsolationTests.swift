import XCTest
@_spi(Internal) @testable import AppleViewModel

private enum ConstructionFailure: Error { case constructor, builder, nested }

@MainActor
private final class ChildViewModel: ViewModel {}

/// Runs a script as the last step of its constructor.
@MainActor
private final class ScriptedViewModel: ViewModel {
    override init() { super.init() }

    init(_ script: (ScriptedViewModel) throws -> Void) rethrows {
        super.init()
        try script(self)
    }
}

/// Resolves its child on first use only.
@MainActor
private final class ServiceViewModel: ViewModel {
    private(set) var children = 0

    var child: ChildViewModel {
        viewModelBinding.read(ViewModelSpec<ChildViewModel> { [self] in
            children += 1
            return ChildViewModel()
        })
    }
}

@MainActor private let serviceSpec = ViewModelSpec<ServiceViewModel>(key: "isolation-service") { ServiceViewModel() }

/// A key that is compared by identity, such as the document that a page shows.
private final class Document: Hashable {
    static func == (lhs: Document, rhs: Document) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// A builder that fails, or releases another instance, affects only what it builds.
@MainActor
final class ConstructionIsolationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TestEnv.reset()
    }

    // MARK: - The ViewModel whose construction failed

    func test_viewModelWhoseConstructorFailedCountsAsDisposed() throws {
        let owner = ViewModelBinding()
        defer { owner.dispose() }
        var escaped: ScriptedViewModel?
        var cleanups: [String] = []
        var notifications = 0
        let spec = ViewModelSpec<ScriptedViewModel>(throwingBuilder: {
            try ScriptedViewModel { new in
                escaped = new
                new.addDispose { cleanups.append("early") }
                new.listen { notifications += 1 }
                throw ConstructionFailure.constructor
            }
        })

        XCTAssertThrowsError(try owner.readThrowing(spec))

        let failed = try XCTUnwrap(escaped)
        XCTAssertEqual(cleanups, ["early"])
        XCTAssertTrue(failed.isDisposed)

        // Async work that the constructor had started goes on after the failure.
        failed.addDispose { cleanups.append("late") }
        XCTAssertEqual(cleanups, ["early", "late"])
        XCTAssertTrue(failed.taskScope.task {}.isCancelled)
        failed.notifyListeners()
        XCTAssertEqual(notifications, 0)
    }

    func test_failedStateViewModelRejectsStates() throws {
        let owner = ViewModelBinding()
        defer { owner.dispose() }
        var escaped: StateViewModel<Int>?
        let spec = ViewModelSpec<StateViewModel<Int>>(throwingBuilder: {
            escaped = StateViewModel(state: 0)
            throw ConstructionFailure.builder
        })
        XCTAssertThrowsError(try owner.readThrowing(spec))

        let failed = try XCTUnwrap(escaped)
        failed.setState(1)
        XCTAssertEqual(failed.state, 0)
    }

    func test_firstUseByALaterBuilderMakesAFailedViewModelWorkAgain() throws {
        let uses: [(StateViewModel<Int>) -> Void] = [{ $0.setState(1) }, { $0.notifyListeners() }]
        for (index, use) in uses.enumerated() {
            let owner = ViewModelBinding()
            defer { owner.dispose() }
            var located: StateViewModel<Int>?
            var notifications = 0
            let spec = ViewModelSpec<StateViewModel<Int>>(throwingBuilder: {
                guard let failed = located else {
                    located = StateViewModel(state: 0)
                    throw ConstructionFailure.builder
                }
                failed.listen { notifications += 1 }
                use(failed)
                return failed
            })
            XCTAssertThrowsError(try owner.readThrowing(spec))

            _ = try owner.readThrowing(spec)

            XCTAssertEqual(notifications, 1, "use \(index)")
        }
    }

    func test_failedViewModelStaysDisposedWhileABuilderOfAnotherTypeRuns() throws {
        let owner = ViewModelBinding()
        defer { owner.dispose() }
        var escaped: ScriptedViewModel?
        XCTAssertThrowsError(try owner.readThrowing(ViewModelSpec<ScriptedViewModel>(throwingBuilder: {
            try ScriptedViewModel { new in
                escaped = new
                throw ConstructionFailure.constructor
            }
        })))
        let failed = try XCTUnwrap(escaped)
        var cleanups = 0

        owner.read(ViewModelSpec<ChildViewModel> {
            failed.addDispose { cleanups += 1 }
            return ChildViewModel()
        })

        XCTAssertEqual(cleanups, 1)
        XCTAssertTrue(failed.isDisposed)
    }

    func test_viewModelStaysDisposedWhileALaterBuilderOfItsTypeRuns() throws {
        let owner = ViewModelBinding()
        defer { owner.dispose() }
        var failed: ScriptedViewModel?
        var wasDisposed: Bool?
        let spec = ViewModelSpec<ScriptedViewModel>(throwingBuilder: {
            try ScriptedViewModel { new in
                wasDisposed = failed?.isDisposed
                guard failed == nil else { return }
                failed = new
                throw ConstructionFailure.constructor
            }
        })
        XCTAssertThrowsError(try owner.readThrowing(spec))

        XCTAssertNoThrow(try owner.readThrowing(spec))

        XCTAssertEqual(wasDisposed, true)
        XCTAssertEqual(failed?.isDisposed, true)
    }

    func test_failedViewModelStaysDisposedInsideTheBuilderAroundItsOwn() throws {
        // Its cleanup uses it while a builder of the same type still runs.
        let page = ViewModelBinding()
        defer { page.dispose() }
        var failed: ScriptedViewModel?
        var cleanups: [String] = []
        page.read(ViewModelSpec<ScriptedViewModel>(key: "root") {
            let root = ScriptedViewModel()
            _ = try? root.viewModelBinding.readThrowing(ViewModelSpec<ScriptedViewModel>(key: "leaf", throwingBuilder: {
                try ScriptedViewModel { new in
                    failed = new
                    new.addDispose { [unowned new] in
                        cleanups.append("early")
                        new.notifyListeners()
                        new.addDispose { cleanups.append("nested") }
                    }
                    throw ConstructionFailure.nested
                }
            }))
            return root
        })

        let leaf = try XCTUnwrap(failed)
        XCTAssertTrue(leaf.isDisposed)
        leaf.addDispose { cleanups.append("late") }
        XCTAssertEqual(cleanups, ["early", "nested", "late"])
        XCTAssertTrue(leaf.taskScope.task {}.isCancelled)
    }

    func test_laterBuilderCanReturnWhatAFailedOneCreated() throws {
        // A service locator keeps the object that it created for the first builder.
        for usesItFirst in [true, false] {
            let page = ViewModelBinding()
            defer { page.dispose() }
            var located: ServiceViewModel?
            var fails = true
            var cleanups: [String] = []
            let spec = ViewModelSpec<ServiceViewModel>(throwingBuilder: {
                let viewModel = located ?? ServiceViewModel()
                located = viewModel
                if fails || usesItFirst {
                    _ = viewModel.child
                    _ = viewModel.taskScope
                    viewModel.addDispose { cleanups.append("fails: \(fails)") }
                }
                if fails { throw ConstructionFailure.builder }
                return viewModel
            })
            XCTAssertThrowsError(try page.readThrowing(spec))
            let viewModel = try XCTUnwrap(located)
            XCTAssertTrue(viewModel.isDisposed)
            XCTAssertEqual(cleanups.count, 1)
            XCTAssertEqual(viewModel.children, 1)

            fails = false
            XCTAssertTrue(page.read(spec) === viewModel)
            XCTAssertFalse(viewModel.isDisposed)
            let child = viewModel.child
            XCTAssertEqual(viewModel.children, 2)
            XCTAssertTrue(child.refHandler.externalOwners.contains { $0 === page })
            let task = viewModel.taskScope.task { try? await Task.sleep(for: .seconds(60)) }
            XCTAssertFalse(task.isCancelled)

            page.dispose()
            XCTAssertTrue(viewModel.isDisposed)
            XCTAssertTrue(child.isDisposed)
            XCTAssertTrue(task.isCancelled)
            XCTAssertEqual(cleanups.count, usesItFirst ? 2 : 1)
        }
    }

    func test_nestedBuilderCanBeTheFirstToUseWhatAFailedOneCreated() throws {
        let page = ViewModelBinding()
        defer { page.dispose() }
        var located: ServiceViewModel?
        var cleanups = 0
        let spec = ViewModelSpec<ServiceViewModel>(throwingBuilder: {
            guard let viewModel = located else {
                located = ServiceViewModel()
                throw ConstructionFailure.builder
            }
            page.read(ViewModelSpec<ScriptedViewModel> {
                _ = viewModel.child
                viewModel.addDispose { cleanups += 1 }
                return ScriptedViewModel()
            })
            return viewModel
        })
        XCTAssertThrowsError(try page.readThrowing(spec))

        let viewModel = page.read(spec)
        let child = viewModel.child
        XCTAssertFalse(viewModel.isDisposed)
        XCTAssertEqual(viewModel.children, 1)
        XCTAssertEqual(cleanups, 0)

        page.dispose()
        XCTAssertEqual(cleanups, 1)
        XCTAssertTrue(child.isDisposed)
    }

    // MARK: - Other ViewModels that the failed one used

    func test_failedConstructorKeepsTheScopesOfAViewModelItUsed() throws {
        let app = ViewModelBinding()
        let page = ViewModelBinding()
        defer { app.dispose(); page.dispose() }
        let service = app.read(serviceSpec)
        let spec = ViewModelSpec<ScriptedViewModel>(throwingBuilder: {
            try ScriptedViewModel { _ in
                // The first use of the scopes that belong to the service.
                _ = service.child
                _ = service.taskScope
                throw ConstructionFailure.constructor
            }
        })

        XCTAssertThrowsError(try page.readThrowing(spec))

        let child = service.child
        XCTAssertEqual(service.children, 1)
        XCTAssertFalse(child.isDisposed)
        XCTAssertFalse(child.refHandler.owners.contains { $0 === page })
        let task = service.taskScope.task { try? await Task.sleep(for: .seconds(60)) }
        XCTAssertFalse(task.isCancelled)

        app.dispose()
        XCTAssertTrue(child.isDisposed)
        XCTAssertTrue(task.isCancelled)
    }

    func test_failedConstructorDoesNotEndAGlobalViewModelItCreated() throws {
        let page = ViewModelBinding()
        defer { page.dispose() }
        var global: ServiceViewModel?
        var cleanups = 0
        var notifications = 0
        let spec = ViewModelSpec<ScriptedViewModel>(throwingBuilder: {
            try ScriptedViewModel { _ in
                let created = ServiceViewModel()
                global = created
                created.addDispose { cleanups += 1 }
                _ = created.child
                throw ConstructionFailure.constructor
            }
        })

        XCTAssertThrowsError(try page.readThrowing(spec))

        let survivor = try XCTUnwrap(global)
        XCTAssertFalse(survivor.isDisposed)
        XCTAssertEqual(cleanups, 0)
        survivor.listen { notifications += 1 }
        survivor.notifyListeners()
        XCTAssertEqual(notifications, 1)
        XCTAssertFalse(survivor.child.isDisposed)
        XCTAssertEqual(survivor.children, 1)
        // Nothing owns it, so its scope has to be closed here.
        survivor.viewModelBinding.dispose()
    }

    func test_globalViewModelDoesNotKeepTheKeyOfTheBuilderThatCreatedIt() {
        for fails in [true, false] {
            var global: ServiceViewModel?
            weak var document: Document?
            do {
                let page = ViewModelBinding()
                defer { page.dispose() }
                let shown = Document()
                document = shown
                _ = try? page.readThrowing(ViewModelSpec<ScriptedViewModel>(key: shown, throwingBuilder: {
                    global = ServiceViewModel()
                    if fails { throw ConstructionFailure.builder }
                    return ScriptedViewModel()
                }))
            }

            XCTAssertNotNil(global)
            XCTAssertNil(document, "fails: \(fails)")
        }
    }

    func test_failedBuilderDoesNotEndWhatANestedOneReturnedAsWell() throws {
        let app = ViewModelBinding()
        let page = ViewModelBinding()
        defer { app.dispose(); page.dispose() }
        var cleanups = 0
        let spec = ViewModelSpec<ServiceViewModel>(key: "primary", throwingBuilder: {
            let service = ServiceViewModel()
            service.addDispose { cleanups += 1 }
            _ = service.child
            app.read(ViewModelSpec<ServiceViewModel>(key: "alias") { service })
            throw ConstructionFailure.builder
        })

        XCTAssertThrowsError(try page.readThrowing(spec))

        let alias: ServiceViewModel = try app.readCached(key: "alias")
        XCTAssertFalse(alias.isDisposed)
        XCTAssertEqual(cleanups, 0)
        let child = alias.child
        XCTAssertEqual(alias.children, 1)
        app.dispose()
        XCTAssertEqual(cleanups, 1)
        XCTAssertTrue(child.isDisposed)
    }

    func test_scopeFollowsItsOwnConstructorAndNotANestedOne() throws {
        let app = ViewModelBinding()
        defer { app.dispose() }
        var childOfFailed: ChildViewModel?

        /// The service is under construction when a nested builder first uses its scope.
        func spec(key: String, nestedFails: Bool) -> ViewModelSpec<ServiceViewModel> {
            ViewModelSpec(key: AnyHashable(key), throwingBuilder: {
                let service = ServiceViewModel()
                let nested = ViewModelSpec<ScriptedViewModel>(throwingBuilder: {
                    childOfFailed = service.child
                    if nestedFails { throw ConstructionFailure.nested }
                    return ScriptedViewModel()
                })
                do {
                    _ = try app.readThrowing(nested)
                } catch ConstructionFailure.nested {
                    return service
                }
                throw ConstructionFailure.builder
            })
        }

        let survivor = try app.readThrowing(spec(key: "survivor", nestedFails: true))
        XCTAssertFalse(survivor.child.isDisposed)
        XCTAssertEqual(survivor.children, 1)

        XCTAssertThrowsError(try app.readThrowing(spec(key: "failed", nestedFails: false)))
        XCTAssertEqual(childOfFailed?.isDisposed, true)
        XCTAssertFalse(survivor.child.isDisposed)
    }

    // MARK: - Owners

    func test_parentUsedByAnotherConstructorKeepsItsOwnOwners() {
        let app = ViewModelBinding()
        let page = ViewModelBinding()
        defer { app.dispose(); page.dispose() }
        let service = app.read(serviceSpec)

        page.read(ViewModelSpec<ScriptedViewModel> { ScriptedViewModel { _ in _ = service.child } })

        XCTAssertEqual(service.child.refHandler.externalOwners.map(\.id), [app.id])
    }

    func test_retainedParentWithoutOwnersJoinsNoPageThatUsesIt() {
        let startup = ViewModelBinding()
        let page = ViewModelBinding()
        defer { startup.dispose(); page.dispose() }
        let service = startup.read(
            ViewModelSpec<ServiceViewModel>(key: "retained", aliveForever: true) { ServiceViewModel() }
        )
        startup.dispose()

        page.read(ViewModelSpec<ScriptedViewModel> { ScriptedViewModel { _ in _ = service.child } })

        XCTAssertTrue(service.child.refHandler.externalOwners.isEmpty)
        page.dispose()
        XCTAssertFalse(service.child.isDisposed)
    }

    func test_globalViewModelJoinsNoPageWhoseBuilderCreatesIt() throws {
        let page = ViewModelBinding()
        defer { page.dispose() }
        var global: ServiceViewModel?

        page.read(ViewModelSpec<ScriptedViewModel> {
            global = ServiceViewModel()
            _ = global?.child
            return ScriptedViewModel()
        })

        let created = try XCTUnwrap(global)
        XCTAssertTrue(created.child.refHandler.externalOwners.isEmpty)
        // Nothing owns it, so its scope has to be closed here.
        created.viewModelBinding.dispose()
    }

    func test_dependenciesOfAConstructorJoinTheResolvingPageAtOnce() {
        let page = ViewModelBinding()
        defer { page.dispose() }
        var owners: [String] = []

        page.read(ViewModelSpec<ServiceViewModel> {
            let service = ServiceViewModel()
            owners = service.child.refHandler.externalOwners.map(\.id)
            return service
        })

        XCTAssertEqual(owners, [page.id])
    }

    // MARK: - Releasing instances of the same type

    func test_builderCanReleaseTheLastInstanceOfItsType() throws {
        func holder(_ key: AnyHashable) -> ViewModelBinding {
            let binding = ViewModelBinding()
            binding.read(ViewModelSpec<ChildViewModel>(key: key) { ChildViewModel() })
            return binding
        }
        let previous = holder(1)
        previous.read(ViewModelSpec<ScriptedViewModel> { ScriptedViewModel() })
        let page = ViewModelBinding()
        defer { previous.dispose(); page.dispose() }
        let spec = ViewModelSpec<ChildViewModel>(key: 3) {
            previous.dispose()
            // Another builder of the type ends while this one still runs.
            holder(2).dispose()
            return ChildViewModel()
        }

        let created = try page.readThrowing(spec)

        XCTAssertFalse(created.isDisposed)
        XCTAssertTrue(page.read(spec) === created)
        // The store of the other type is gone, although a builder was running.
        XCTAssertEqual(InstanceManager.shared.debugStoreCount, 1)
        page.dispose()
        XCTAssertTrue(created.isDisposed)
        XCTAssertEqual(InstanceManager.shared.debugStoreCount, 0)
    }
}
