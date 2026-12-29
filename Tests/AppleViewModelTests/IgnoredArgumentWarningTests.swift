#if DEBUG
import XCTest
@testable import AppleViewModel

@MainActor
private final class ValueViewModel: ViewModel {
    let value: Int
    init(_ value: Int) {
        self.value = value
        super.init()
    }
}

@MainActor
private final class ScopeViewModel: ViewModel {}

@MainActor
private final class WarningLog {
    private(set) var messages: [String] = []

    init(isLoggingEnabled: Bool = true) {
        ViewModel.initialize(config: ViewModelConfig(isLoggingEnabled: isLoggingEnabled))
        InstanceManager.shared.debugWarningHandler = { [unowned self] in messages.append($0) }
    }
}

/// An unkeyed spec resolves one instance per binding, whatever its arguments are.
@MainActor
final class IgnoredArgumentWarningTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TestEnv.reset()
    }

    private let spec = ViewModelSpecWithArg<ValueViewModel, Int>(builder: { ValueViewModel($0) })

    func test_anotherArgumentIsReportedOncePerInstance() {
        let log = WarningLog()
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        XCTAssertEqual(binding.read(spec(1)).value, 1)
        XCTAssertEqual(binding.read(spec(1)).value, 1)
        XCTAssertEqual(log.messages, [])

        // The stale instance is what makes the silent case hard to notice.
        XCTAssertEqual(binding.read(spec(2)).value, 1)
        XCTAssertEqual(binding.read(spec(3)).value, 1)
        XCTAssertEqual(log.messages.count, 1)
        XCTAssertTrue(
            log.messages[0].contains("ValueViewModel was built with 1 but is now requested with 2"),
            log.messages[0]
        )

        binding.recycle(binding.read(spec(3)))
        XCTAssertEqual(binding.read(spec(4)).value, 4)
        XCTAssertEqual(log.messages.count, 1)
        binding.watch(spec(5))
        XCTAssertEqual(log.messages.count, 2)
    }

    func test_scopeOfAParentReportsAsWell() {
        let log = WarningLog()
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        let scope = binding.read(ViewModelSpec<ScopeViewModel> { ScopeViewModel() }).viewModelBinding

        scope.read(spec(1))
        scope.read(spec(2))

        XCTAssertEqual(log.messages.count, 1)
    }

    func test_reportNamesTheArgumentOfTheInstanceAfterItWasReleased() throws {
        let log = WarningLog()
        let binding = ViewModelBinding()
        let other = ViewModelBinding()
        defer { binding.dispose(); other.dispose() }
        let viewModel = binding.read(spec(1))
        let kept: ValueViewModel = try other.readCached()
        XCTAssertTrue(kept === viewModel)

        // The other binding keeps the instance, so it is resolved again.
        binding.unbind(viewModel)
        XCTAssertTrue(binding.read(spec(1)) === viewModel)
        XCTAssertEqual(log.messages, [])
        binding.unbind(viewModel)
        XCTAssertTrue(binding.read(spec(2)) === viewModel)
        XCTAssertEqual(log.messages.count, 1)
        XCTAssertTrue(log.messages.allSatisfy { $0.contains("built with 1 but") })
    }

    func test_everyArgumentOfEveryArityIsCompared() {
        let log = WarningLog()
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        let two = ViewModelSpecWithArg2<ValueViewModel, Int, Int>(builder: { _, _ in ValueViewModel(0) })
        let three = ViewModelSpecWithArg3<ValueViewModel, Int, Int, Int>(builder: { _, _, _ in ValueViewModel(0) })
        let four = ViewModelSpecWithArg4<ValueViewModel, Int, Int, Int, Int>(
            builder: { _, _, _, _ in ValueViewModel(0) }
        )
        let calls: [(Int) -> ViewModelSpec<ValueViewModel>] = [
            { self.spec($0) },
            { two($0, 0) }, { two(0, $0) },
            { three($0, 0, 0) }, { three(0, $0, 0) }, { three(0, 0, $0) },
            { four($0, 0, 0, 0) }, { four(0, $0, 0, 0) }, { four(0, 0, $0, 0) }, { four(0, 0, 0, $0) }
        ]

        for (index, call) in calls.enumerated() {
            binding.read(call(7))
            binding.recycle(binding.read(call(8)))
            XCTAssertEqual(log.messages.count, index + 1, "call \(index)")
            XCTAssertTrue(log.messages.last?.contains("with 7 but is now requested with 8") == true)
        }
    }

    func test_plainValuesOfEveryKindAreCompared() {
        enum Mode: Hashable { case light, dark, custom(level: Int, name: String) }
        struct Route: Hashable { var id: Int; var title: String?; var link: URL }
        let link = URL(string: "https://example.com")!
        let log = WarningLog()
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        let any = ViewModelSpecWithArg<ValueViewModel, Any>(builder: { _ in ValueViewModel(0) })
        let changes: [(Any, Any)] = [
            ("a", "b"), (1.5, 2.5), (true, false), (Mode.light, Mode.dark),
            (Mode.custom(level: 1, name: "a"), Mode.custom(level: 2, name: "a")),
            (Int?.none as Any, Int?.some(1) as Any), (link, link.appendingPathComponent("a")),
            (Route(id: 1, link: link), Route(id: 1, title: "a", link: link))
        ]

        for (index, change) in changes.enumerated() {
            binding.read(any(change.0))
            binding.recycle(binding.read(any(change.1)))
            XCTAssertEqual(log.messages.count, index + 1, "\(change)")
        }
    }

    func test_argumentsThatCannotBeComparedAreNotReported() {
        final class Service: NSObject {}
        struct Options { var flag: Bool }
        struct Row: Hashable { var id: Int; var service: Service }
        struct Action: Hashable {
            var id: Int
            var run: () -> Void
            static func == (lhs: Action, rhs: Action) -> Bool { lhs.id == rhs.id }
            func hash(into hasher: inout Hasher) { hasher.combine(id) }
        }
        indirect enum List: Hashable { case end, node(Int, List) }
        func chain(_ length: Int) -> List { (0..<length).reduce(.end) { .node($1, $0) } }
        let log = WarningLog()
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        let spec = ViewModelSpecWithArg4<ValueViewModel, NSObject, () -> Void, Double, Options>(
            builder: { _, _, _, _ in ValueViewModel(0) }
        )

        // A view can create all of these again in every body evaluation.
        binding.read(spec(Service(), {}, .nan, Options(flag: true)))
        binding.read(spec(Service(), {}, .nan, Options(flag: false)))
        let any = ViewModelSpecWithArg<ValueViewModel, Any>(builder: { _ in ValueViewModel(0) })
        let changes: [(Any, Any)] = [
            (Row(id: 1, service: Service()), Row(id: 1, service: Service())),
            (Action(id: 1, run: {}), Action(id: 2, run: {})),
            ([1], [1, 2]), (Set([1]), Set([2])), (["a": 1], ["a": 2]),
            (Data(count: 2000), Data(count: 2001)), (chain(5000), chain(5001))
        ]
        for change in changes {
            binding.recycle(binding.read(any(change.0)))
            binding.read(any(change.0))
            binding.read(any(change.1))
        }

        XCTAssertEqual(log.messages, [])
    }

    func test_argumentsDoNotKeepThePageAlive() {
        final class Page: NSObject {}
        struct Arguments: Hashable { var id: Int; var page: Page }
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        let spec = ViewModelSpecWithArg<ValueViewModel, Arguments>(builder: { ValueViewModel($0.id) })
        weak var closed: Page?
        do {
            let page = Page()
            closed = page
            binding.read(spec(Arguments(id: 1, page: page)))
        }

        XCTAssertNil(closed)
    }

    func test_keyedAndPlainSpecsAreNotReported() {
        let log = WarningLog()
        let binding = ViewModelBinding()
        defer { binding.dispose() }
        let perValue = ViewModelSpecWithArg<ValueViewModel, Int>(
            builder: { ValueViewModel($0) }, key: { AnyHashable($0) }
        )
        let shared = ViewModelSpecWithArg2<ValueViewModel, Int, Int>(
            builder: { value, _ in ValueViewModel(value) }, key: { _, _ in "shared" }
        )
        XCTAssertEqual(binding.read(perValue(1)).value, 1)
        XCTAssertEqual(binding.read(perValue(2)).value, 2)
        XCTAssertEqual(binding.read(shared(3, 0)).value, 3)
        XCTAssertEqual(binding.read(shared(4, 0)).value, 3)
        XCTAssertEqual(binding.read(shared(5, 0)).value, 3)

        // An instance is only compared with a call of the kind that built it.
        let plain = ViewModelSpec<ValueViewModel> { ValueViewModel(0) }
        binding.read(plain)
        binding.read(spec(1))
        binding.read(spec(2))
        binding.recycle(binding.read(plain))
        XCTAssertEqual(binding.read(spec(3)).value, 3)
        XCTAssertEqual(binding.read(plain).value, 3)

        XCTAssertEqual(log.messages, [])
    }

    func test_nothingIsReportedWithoutLogging() {
        let log = WarningLog(isLoggingEnabled: false)
        let binding = ViewModelBinding()
        defer { binding.dispose() }

        binding.read(spec(1))
        binding.read(spec(2))

        XCTAssertEqual(log.messages, [])
    }
}
#endif
