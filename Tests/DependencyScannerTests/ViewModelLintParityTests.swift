import XCTest
@testable import DependencyScannerCore

/// What a syntax-only lint has to know about values that pass through other
/// expressions, and when its fixes keep the meaning of the code.
final class ViewModelLintParityTests: XCTestCase {
    private func lint(_ body: String) -> [ViewModelLintWarning] {
        ViewModelLint.scan([ScannerSource(path: "/Feature.swift", text: """
        class Child: ViewModel {}
        class Other: ViewModel {}
        let childSpec = ViewModelSpec<Child> { Child() }
        \(body)
        """)]).warnings
    }

    private func fixed(_ text: String, context: String = "") -> String? {
        ViewModelLint.fix([ScannerSource(path: "/Feature.swift", text: text)],
                          context: [ScannerSource(path: "/Other.swift", text: context)]).changed.first?.text
    }

    /// Whether `property` of a host becomes a getter, next to `members` and, in
    /// the same file, `declarations`.
    private func getterIsOffered(_ property: String = "lazy var child = binding.read(childSpec)", in host: String = "class Host",
                                 members: String = "", declarations: String = "", context: String = "") -> Bool {
        fixed("""
        class Child: ViewModel {}
        let childSpec = ViewModelSpec<Child> { Child() }
        let itemSpec = ViewModelSpecWithArg<Child, Int>(builder: { _ in Child() }, key: { $0 })
        let appBinding = ViewModelBinding()
        \(host) {
            let binding = ViewModelBinding()
            \(property)
            \(members)
        }
        \(declarations)
        """, context: context) != nil
    }

    /// The keys that the fix gives the specs of `text`, in order.
    private func addedKeys(_ text: String, context: String = "") -> [String]? {
        fixed(text, context: context)?.components(separatedBy: "key: ").compactMap { part in
            part.range(of: ", aliveForever").map { String(part[..<$0.lowerBound]) }
        }
    }

    private func assertUnfixed(_ source: String, _ rule: ViewModelLintRule, count: Int = 1,
                               file: StaticString = #filePath, line: UInt = #line) {
        let warnings = ViewModelLint.scan([ScannerSource(path: "/Feature.swift", text: source)]).warnings
        XCTAssertEqual(warnings.map(\.rule), Array(repeating: rule, count: count), file: file, line: line)
        XCTAssertNil(fixed(source), file: file, line: line)
    }

    // MARK: - cached-view-model

    func testValuesThatPassThroughAChoiceOrACastAreStored() {
        let warnings = lint("""
        class Host {
            let binding = ViewModelBinding()
            lazy var parenthesized = (binding.read(childSpec))
            lazy var cast = binding.read(childSpec) as Child
            lazy var fallback: Child = given ?? binding.read(childSpec)
            lazy var chosen: Child = flag ? binding.read(childSpec) : other ? binding.watch(childSpec) : given
            lazy var last: Child = flag ? given : binding.read(childSpec)
            lazy var branch: Child = if flag { binding.read(childSpec) } else if other { given } else { binding.watch(childSpec) }
            lazy var matched: Child = switch flag {
                case true: if other { binding.read(childSpec) } else { given }
                case false: given
            }
            lazy var applied: Child = { binding.read(childSpec) }()
            lazy var returned: Child = {
                prepare()
                return binding.read(childSpec)
            }()
            lazy var counted: Child = count > 1 ? binding.watch(childSpec) : binding.read(childSpec)
            lazy var unwrapped: Child = binding.maybeReadCached(key: "child")!
        }
        """)
        XCTAssertEqual(warnings.map(\.rule), Array(repeating: .cachedViewModel, count: 14))
        XCTAssertEqual(warnings.map(\.location.line), [6, 7, 8, 9, 9, 10, 11, 11, 13, 16, 19, 21, 21, 22])
    }

    func testAssignmentsStoreTheChosenValue() {
        let warnings = lint("""
        class Host {
            let binding = ViewModelBinding()
            var optionalBinding: ViewModelBinding?
            var child: Child?
            func start() {
                child = flag ? binding.read(childSpec) : nil
                self.child = child ?? binding.watch(childSpec)
                run { [weak self] in self?.child = self?.binding.read(childSpec) }
                child = optionalBinding?.read(childSpec)
                child = optionalBinding!.read(childSpec)
                child = await binding.read(childSpec)
            }
        }
        """)
        XCTAssertEqual(warnings.map(\.rule), Array(repeating: .cachedViewModel, count: 6))
        XCTAssertEqual(warnings.map(\.location.line), [9, 10, 11, 12, 13, 14])
    }

    func testAValueThatDecidesOrIsComparedIsNotStored() {
        XCTAssertEqual(lint("""
        class Host {
            let binding = ViewModelBinding()
            var child: Child?
            var isGiven = false
            var total = 0
            var forwarded: Child? { get { box.child } set { box.child = newValue } }
            lazy var decided = isReady(binding.read(childSpec)) ? 1 : 2
            lazy var condition = binding.read(childSpec) === given ? given : nil
            lazy var compared = binding.read(childSpec) === given
            lazy var checked = binding.read(childSpec) is Child
            lazy var member = binding.read(childSpec).title
            lazy var pair = (binding.read(childSpec), 1)
            lazy var labeled = describe(child: binding.read(childSpec))
            lazy var branch = if binding.read(childSpec).isReady { 1 } else { 2 }
            lazy var matched = switch binding.read(childSpec).phase { case .a: 1; default: 2 }
            lazy var later: () -> Child = { binding.read(childSpec) }
            lazy var mapped = items.map { binding.read(childSpec).title(of: $0) }
            lazy var made = make { binding.read(childSpec) }
            lazy var returned = make { return binding.read(childSpec) }
            lazy var setUp: Void = { binding.watch(childSpec) }()
            lazy var setUpAsWell: () = { binding.watch(childSpec) }()
            lazy var startOnce = { if flag { binding.watch(childSpec) } }()
            lazy var startOneOnce = { if flag { binding.watch(childSpec) } else if other { binding.watch(childSpec) } }()
            lazy var title = {
                binding.watch(childSpec)
                binding.watch(childSpec)
                func helper() -> Child { return binding.read(childSpec) }
                var implicit: Child { return binding.read(childSpec) }
                var explicit: Child { get { return binding.read(childSpec) } }
                return helper().title
            }()
            func start() {
                isGiven = binding.read(childSpec) === given
                total += binding.read(childSpec)
                forwarded = binding.read(childSpec)
                if flag { binding.read(childSpec) }
                binding.read(childSpec).child = child
                child.name = flag ? binding.read(childSpec).name : ""
                func helper() -> Child { return binding.read(childSpec) }
            }
        }
        """), [])
    }

    func testAValueThatAPatternBindsIsNoProperty() {
        XCTAssertEqual(lint("""
        class Host {
            let binding = ViewModelBinding()
            var child: Child?
            func start() {
                guard var child = child else { return }
                child = binding.read(childSpec)
            }
            func choose() {
                if var child = other { child = binding.read(childSpec) }
                if case .some(var child) = other { child = binding.read(childSpec) }
                while var child = next() { child = binding.read(childSpec) }
                for var child in all { child = binding.read(childSpec) }
                switch other {
                case .some(var child): child = binding.read(childSpec)
                case .none:
                    var (child, count) = (given, 1)
                    child = binding.read(childSpec)
                }
                do { try run() } catch var child { child = binding.read(childSpec) }
            }
        }
        """), [])
        // Outside of what the pattern binds, the name is the property again.
        XCTAssertEqual(lint("""
        class Host {
            let binding = ViewModelBinding()
            var child: Child?
            func start() {
                if #available(macOS 14, *), var child = other { use(child) } else { child = binding.read(childSpec) }
                for child in all { use(child) }
                while let child = next() { use(child) }
                child = binding.read(childSpec)
                guard let child = child else { return }
            }
        }
        """).map(\.location.line), [8, 11])
    }

    func testAGlobalVariableIsNoLocalName() {
        XCTAssertEqual(lint("""
        let binding = ViewModelBinding()
        #if DEBUG
        var child: Child?
        #endif
        func start() { child = binding.read(childSpec) }
        func run(with child: Child?) { var child = child; child = binding.read(childSpec) }
        """).map(\.location.line), [8])
    }

    func testClassesInsideAFunctionAreNotChecked() {
        // Their names are not indexed, so they could stand for something else.
        XCTAssertEqual(lint("""
        func start() {
            class Page: NSObject { lazy var child = viewModelBinding.read(childSpec) }
        }
        """), [])
        // Nor does one make a ViewModel of whatever has its name elsewhere.
        XCTAssertEqual(lint("""
        func start() {
            class Draft: ViewModel {}
        }
        let draft = Draft()
        """), [])
    }

    func testCachedLookupsAreStoredToo() {
        let warnings = lint("""
        class Host {
            let binding = ViewModelBinding()
            lazy var first: Child? = binding.maybeReadCached(key: "a")
            lazy var second: Child? = binding.maybeWatchCached(key: "a")
            lazy var third: Child = try! binding.readCached(key: "a")
            lazy var fourth: Child = try! binding.watchCached(key: "a")
            var child: Child?
            func start() throws {
                child = try binding.maybeReadCachedThrowing(key: "a")
                child = try binding.maybeWatchCachedThrowing(key: "a")
                child = ViewModel.maybeReadCached(key: "a")
                child = try AppleViewModel.ViewModel.readCached(key: "a")
                child = Cache.readCached(key: "a")
                child = cache.maybeReadCached(key: "a")
            }
            var fresh: Child? { binding.maybeReadCached(key: "a") }
        }
        enum Legacy {
            final class ViewModel {}
            static let child: Child? = ViewModel.maybeReadCached(key: "a")
        }
        """)
        XCTAssertEqual(warnings.map(\.rule), Array(repeating: .cachedViewModel, count: 8))
        XCTAssertEqual(warnings.map(\.location.line), [6, 7, 8, 9, 12, 13, 14, 15])
    }

    // MARK: - unmanaged-construction

    func testAChosenBuilderPermitsConstruction() {
        XCTAssertEqual(lint("""
        let conditional = ViewModelSpec<Child>(builder: flag ? { Child() } : { Child(preview: true) })
        let parenthesized = ViewModelSpec<Child>(builder: ({ Child() }))
        let matched = ViewModelSpec<Child>(builder: switch mode {
            case .live: { Child() }
            case .preview: { Child(preview: true) }
        })
        let throwing = ViewModelSpec<Child>(throwingBuilder: if flag { { Child() } } else { { Child(preview: true) } })
        """), [])
    }

    func testOtherClosuresOfASpecDoNotPermitConstruction() {
        XCTAssertEqual(lint("""
        let chosen = ViewModelSpecWithArg<Child, Int>(
            builder: { _ in Child() },
            key: flag ? { _ in name(Child()) } : { _ in "b" }
        )
        let labeled = ViewModelSpecWithArg<Child, Int> { _ in Child() } key: { _ in name(Child()) }
        let trailing = ViewModelSpecWithArg<Child, Int>(builder: { _ in Child() }) { _ in isKept(Child()) }
        let nested = ViewModelSpec<Child> {
            struct Helper { func make() -> Child { Child() } }
            return Child()
        }
        """).map(\.location.line), [6, 8, 9, 11])
    }

    func testAContextualSpecPermitsConstructionWhereItsTypeIsDeclared() {
        XCTAssertEqual(lint("""
        enum Specs {
            static var implicit: ViewModelSpec<Child> { .init(key: "a") { Child() } }
            static var explicit: ViewModelSpec<Child> { get { return .init(key: "a") { Child() } } }
            static func make(_ id: String) -> ViewModelSpec<Child> { .init(key: id) { Child() } }
            static func log(_ id: String) -> ViewModelSpec<Child> {
                print(id)
                return .init(key: id, builder: { Child() })
            }
            static let chosen: ViewModelSpec<Child> = flag ? .init { Child() } : .init { Child(preview: true) }
            static func use(spec: ViewModelSpec<Child> = .init { Child() }) {}
        }
        """), [])
    }

    func testFunctionsAndTypesThatMakeSpecsTakeBuilders() {
        XCTAssertEqual(lint("""
        func keyed<VM: ViewModel>(_ key: String, builder: @escaping () -> VM) -> ViewModelSpec<VM> {
            ViewModelSpec(key: key, builder: builder)
        }
        enum Specs {
            static func shared<VM>(make: @escaping () -> VM) -> AppleViewModel.ViewModelSpec<VM> { .init(builder: make) }
        }
        final class ClosureFactory: ViewModelFactory {
            let make: () -> Child
            init(make: @escaping () -> Child) { self.make = make }
            func build() -> Child { make() }
        }
        let a = keyed("a") { Child() }
        let b = keyed("b", builder: { Child() })
        let c = Specs.shared(make: { Child() })
        let d = ClosureFactory(make: { Child() })
        let e = ClosureFactory { Child() }
        func named<VM>(_ key: () -> String, builder: @escaping () -> VM) -> ViewModelSpec<VM> {
            ViewModelSpec(key: key(), builder: builder)
        }
        func opaque(_ make: @escaping () -> Child) -> some ViewModelFactory<Child> { ClosureFactory(make: make) }
        func erased(_ make: @escaping () -> Child) -> (any ViewModelFactory<Child>)? { ClosureFactory(make: make) }
        let f = named { "f" } builder: { Child() }
        let g = opaque { Child() }
        let h = erased { Child() }
        """), [])
    }

    func testOtherFunctionsDoNotTakeBuilders() {
        XCTAssertEqual(lint("""
        func keep(_ make: () -> Child) -> Child { make() }
        func overloaded(_ make: () -> Child) -> ViewModelSpec<Child> { ViewModelSpec(builder: make) }
        func overloaded(_ make: () -> Child, name: String) -> Child { make() }
        func run(_ make: () -> Child) {}
        let a = keep { Child() }
        let b = overloaded { Child() }
        let c = unknown(builder: { Child() })
        let d: Void = run { Child() }
        """).map(\.location.line), [8, 9, 10, 11])
    }

    func testFactoryProtocolsAndTheirExtensionsPermitConstruction() {
        XCTAssertEqual(lint("""
        protocol ChildFactory: ViewModelFactory {}
        extension ChildFactory { func build() -> Child { Child() } }
        final class Concrete: ChildFactory { func buildThrowing() throws -> Child { Child() } }
        extension ViewModelFactory where VM == Other { func build() -> Other { Other() } }
        """), [])
        XCTAssertEqual(lint("""
        protocol Plain {}
        extension Plain { func build() -> Child { Child() } }
        """).map(\.rule), [.unmanagedConstruction])
    }

    func testInitializersOfAFactoryTakeBuilders() {
        XCTAssertEqual(lint("""
        class ClosureFactory: ViewModelFactory {
            init(make: @escaping () -> Child) {}
            convenience init(preview: Bool) { self.init(make: { Child(preview: preview) }) }
        }
        final class ChildFactory: ClosureFactory { init() { super.init(make: { Child() }) } }
        extension ViewModelSpec where T == Child {
            static var live: Self { Self(key: "live") { Child() } }
            static func preview() -> Self { Self.init(key: "preview") { Child() } }
        }
        let a = register(.init(key: "a") { Child() })
        let b = register(.preview { Child() })
        """), [])
        XCTAssertEqual(lint("""
        class Host { init(make: @escaping () -> Child) {} }
        final class Page: Host { init() { super.init(make: { Child() }) } }
        let page = Host(make: { Child() })
        final class PageFactory: ViewModelFactory {
            let page = Host.init(make: { Child() })
            func build() -> Child { Child() }
        }
        """).map(\.location.line), [5, 6, 8])
    }

    func testADefaultBuilderPermitsConstruction() {
        XCTAssertEqual(lint("""
        final class ChildFactory: ViewModelFactory {
            let make: () -> Child
            var preview: () -> Child = flag ? { Child(preview: true) } : { Child() }
            static let live = { Child() }
            init(make: @escaping () -> Child = { Child() }) { self.make = make }
            func build() -> Child { make() }
        }
        func spec(make: @escaping () -> Child = { Child() }) -> ViewModelSpec<Child> { ViewModelSpec(builder: make) }
        extension ViewModelSpec where T == Child {
            static func preview(_ make: @escaping () -> Child = { Child() }) -> Self { Self(builder: make) }
        }
        """), [])
        XCTAssertEqual(lint("""
        final class Host {
            let make: () -> Child = { Child() }
            let pair = (first: { Child() }, 1)
            init(make: @escaping () -> Child = { Child() }) {}
        }
        func start(make: @escaping () -> Child = { Child() }) {}
        func spec(key: () -> String = { name(Child()) }) -> ViewModelSpec<Child> { ViewModelSpec(key: key(), builder: build) }
        final class ChildFactory: ViewModelFactory {
            let key: () -> AnyHashable = { name(Child()) }
            func build() -> Child { Child() }
            func preview() { let make = { Child() } }
        }
        let make = { Child() }
        """).map(\.location.line), [5, 6, 7, 9, 10, 12, 14, 16])
    }

    // MARK: - Computed property fix

    func testCachedFixKeepsCommentsAndOtherModifiers() {
        XCTAssertEqual(fixed("""
        class Child: ViewModel {}
        let childSpec = ViewModelSpec<Child> { Child() }
        final class Host {
            let binding = ViewModelBinding()
            /// Documented.
            private(set) lazy /* once */ var child /* name */ = /* why */ binding.read(childSpec) // after
            lazy var annotated: Child? = binding.watch(childSpec)
        }
        """), """
        class Child: ViewModel {}
        let childSpec = ViewModelSpec<Child> { Child() }
        final class Host {
            let binding = ViewModelBinding()
            /// Documented.
            /* once */ var child: Child /* name */ { /* why */ binding.read(childSpec) } // after
            var annotated: Child? { binding.watch(childSpec) }
        }
        """)
    }

    func testCachedFixKeepsALineCommentBeforeTheValue() {
        XCTAssertEqual(fixed("""
        class Child: ViewModel {}
        let childSpec = ViewModelSpec<Child> { Child() }
        let binding = ViewModelBinding()
        @MainActor public let shared: Child = // global
            binding.read(childSpec)
        """), """
        class Child: ViewModel {}
        let childSpec = ViewModelSpec<Child> { Child() }
        let binding = ViewModelBinding()
        @MainActor public var shared: Child { // global
            binding.read(childSpec) }
        """)
    }

    func testCachedFixNeedsAPropertyThatIsResolvedOnTheFirstAccess() {
        // The value of these is made with their object, where a nonisolated function can read it.
        XCTAssertFalse(getterIsOffered("let child: Child = appBinding.read(childSpec)"))
        XCTAssertFalse(getterIsOffered("var child: Child = appBinding.read(childSpec)"))
        // A memberwise initializer has a parameter for it, and a copy has the same one.
        XCTAssertFalse(getterIsOffered("var child: Child = appBinding.read(childSpec)", in: "struct Host"))
        XCTAssertFalse(getterIsOffered("lazy var child = appBinding.read(childSpec)", in: "struct Host"))
        XCTAssertFalse(getterIsOffered("#if DEBUG\nlazy var child = appBinding.read(childSpec)\n#endif", in: "struct Host"))
        XCTAssertTrue(getterIsOffered("#if DEBUG\nlazy var child = appBinding.read(childSpec)\n#endif"))
        for host in ["class Host", "struct Host", "enum Host", "actor Host", "extension Host"] {
            XCTAssertTrue(getterIsOffered("static let child = appBinding.read(childSpec)", in: host), host)
        }
        XCTAssertTrue(getterIsOffered("", declarations: "let child = appBinding.read(childSpec)"))
    }

    func testCachedFixNeedsAPropertyThatCanBeComputed() {
        for property in ["@Published var child: Child = binding.read(childSpec)",
                         "@ObservationIgnored lazy var child = binding.read(childSpec)",
                         "weak lazy var child: Child? = binding.read(childSpec)",
                         "nonisolated(unsafe) lazy var child: Child = binding.read(childSpec)",
                         "lazy var child: Child = { binding.read(childSpec) }()",
                         "lazy var child: Child = try! binding.readThrowing(childSpec)",
                         "lazy var child: Child = binding.read(childSpec) { didSet { log() } }",
                         "lazy var child: Child = binding.read(childSpec), count = 0",
                         "lazy var child: Child = isMain ? binding.read(childSpec) : given",
                         // A lookup does not make the instance that it finds.
                         "lazy var child: Child? = binding.maybeReadCached(key: \"child\")",
                         "lazy var child: Child = try! binding.watchCached(tag: \"child\")"] {
            assertUnfixed("""
            class Child: ViewModel {}
            let childSpec = ViewModelSpec<Child> { Child() }
            let binding = ViewModelBinding()
            final class Host {
                \(property)
            }
            """, .cachedViewModel)
        }
    }

    func testCachedFixNeedsABindingThatStays() {
        for binding in ["let own = ViewModelBinding()", "var own = ViewModelBinding()", "lazy var own = ViewModelBinding()",
                        "static let own = ViewModelBinding()", "let own = ViewModelBinding(); deinit { own.dispose() }"] {
            XCTAssertTrue(getterIsOffered("lazy var child = own.read(childSpec)", members: binding), binding)
        }
        XCTAssertTrue(getterIsOffered("lazy var child = Host.own.read(childSpec)", members: "static let own = ViewModelBinding()"))
        for binding in ["var own: ViewModelBinding { ViewModelBinding() }", "@Injected var own: ViewModelBinding",
                        "var own = ViewModelBinding(); func reconnect() { own = ViewModelBinding() }",
                        "var own: ViewModelBinding! = ViewModelBinding(); func stop() { own?.dispose() }",
                        "let own = ViewModelBinding(); func close() { own.dispose() }",
                        "let own = ViewModelBinding(); override func dispose() { self.own.dispose() }"] {
            XCTAssertFalse(getterIsOffered("lazy var child = own.read(childSpec)", members: binding), binding)
        }
        // A getter in a subclass can return another one each time.
        XCTAssertFalse(getterIsOffered(declarations: "class Sub: Host { override var binding: ViewModelBinding { ViewModelBinding() } }"))
        // That of another type does not count, except where the type is unknown.
        XCTAssertTrue(getterIsOffered(declarations: "class Page { let binding = ViewModelBinding(); func close() { binding.dispose() } }"))
        XCTAssertTrue(getterIsOffered(declarations: "func close(_ page: Page) { page.binding.dispose() }"))
        XCTAssertFalse(getterIsOffered(declarations: "func close(_ host: Host) { host.binding.dispose() }"))
        XCTAssertFalse(getterIsOffered(declarations: "let closeAll = { pages.forEach { $0.binding.dispose() } }"))
        XCTAssertTrue(getterIsOffered("lazy var child = viewModelBinding.read(childSpec)"))
        XCTAssertTrue(getterIsOffered("lazy var child = self.viewModelBinding.read(childSpec)"))
    }

    // MARK: Constant specs

    private func getterIsOffered(reading spec: String, members: String = "", declarations: String = "") -> Bool {
        getterIsOffered("lazy var child: Child = binding.read(\(spec))", members: members, declarations: declarations)
    }

    func testCachedFixNeedsASpecThatStays() {
        let specs = """
        enum Specs {
            static let stored = ViewModelSpec<Child> { Child() }
            static var changing = ViewModelSpec<Child> { Child() }
            @Wrapped static var wrapped = ViewModelSpec<Child> { Child() }
            static var computed: ViewModelSpec<Child> { .stored }
            static var made: ViewModelSpec<Child> { ViewModelSpec<Child>(key: "a") { Child(date: Date()) } }
            static var fresh: ViewModelSpec<Child> { ViewModelSpec(key: UUID()) { Child() } }
            static var logged: ViewModelSpec<Child> { log(); return stored }
            static var alias: ViewModelSpec<Child> { Specs.stored }
            static var circular: ViewModelSpec<Child> { circular }
        }
        """
        for spec in ["Specs.stored", "Specs.made", "Specs.alias", "imported", "Imported.spec",
                     "ViewModelSpec<Child>(key: id) { Child(date: Date()) }",
                     "ViewModelSpec<Child>(key: \"a\", builder: { Child(date: Date()) })", "ViewModelSpec { Child() }"] {
            XCTAssertTrue(getterIsOffered(reading: spec, members: "let id = 1", declarations: specs), spec)
        }
        for spec in ["Specs.changing", "Specs.wrapped", "Specs.computed", "Specs.fresh", "Specs.logged", "Specs.circular", "Specs.missing",
                     "self.imported", "makeSpec()", "makeSpec(1)", ".stored", "specs[0]", "ViewModelSpec<Child>(key: Counter.next()) { Child() }"] {
            XCTAssertFalse(getterIsOffered(reading: spec, declarations: specs), spec)
        }
        // Another file can hide which of two declarations it is.
        let sources = ["let spec = ViewModelSpec<Child> { Child() }", "let spec = ViewModelSpec<Child> { Child() }",
                       "class Host { lazy var child: Child = viewModelBinding.read(spec) }"].enumerated()
            .map { ScannerSource(path: "/\($0.offset).swift", text: $0.element) }
        XCTAssertEqual(ViewModelLint.fix(sources).changed.map(\.path), [])
        XCTAssertEqual(ViewModelLint.fix([sources[0], sources[2]], context: [sources[1]]).changed.map(\.path), ["/2.swift"])
        XCTAssertFalse(getterIsOffered(reading: "()"))
    }

    func testCachedFixNeedsArgumentsThatStay() {
        let members = """
        let id: Int
        var page = 0
        let route: Route
        let next: Route?
        let session: Session
        let live: any Live
        let url: URL
        let route2 = Route(id: 1)
        static let defaultID = 1
        @Wrapped var wrapped: Int
        var current: Int { id }
        var explicit: Int { get { return self.id } }
        var changing: Int { page }
        var fresh: Int { counter += 1; return counter }
        var circular: Int { circular }
        var `default`: Int { makeID() }
        """
        let declarations = """
        struct Route {
            var id: Int
            let query = 1
            var next: Int { id + 1 }
            static var last = 1
            static let first = 1
            lazy var cached = 1
        }
        class Session { let id = 1; var userID = 1; var open: Int { 1 }; final var title: Int { 2 } }
        class GuestSession: Session { override var open: Int { userID } }
        protocol Live { var userID: Int { get } }
        extension Live { var version: Int { 1 } }
        enum Tab: Int { case home = 1, item(Int); static let main = Tab.home; var order: Int { 1 } }
        let globalID = 1
        var globalPage = 1
        """
        for value in ["1", "-1", "id", "self.id", "(id)", "Host.defaultID", "Self.defaultID", "Int(\"1\")!", "id + 1", "id > 0 ? id : 2",
                      "id as Int", "route.id", "route.next", "self.route.query", "route2.id", "Route.first", "session.id", "session.title",
                      "live.version", "current", "explicit", "globalID", "Tab.home.rawValue", "Tab.main.rawValue", "Tab.home.order",
                      "url.port!", "url.port ?? 1", "Int(url.path)!", "next?.id ?? 0"] {
            XCTAssertTrue(getterIsOffered(reading: "itemSpec(\(value))", members: members, declarations: declarations), value)
        }
        for value in ["page", "self.page", "wrapped", "changing", "fresh", "circular", "self.default", "unknown", "self.unknown", "state.selectedID",
                      "makeID()", "Int()", "ids[0]", "ids.count", "url.path.count", "Route.last", "session.userID", "session.open", "live.userID", "globalPage",
                      "Date.now", ".now", "ProcessInfo.processInfo.processorCount", "Date().hashValue", "{ 1 }()", "counter += 1",
                      "Int(page)", "Int(makeID())", "id > page ? 1 : 2", "[page][0]", "Tab.unknown.rawValue"] {
            XCTAssertFalse(getterIsOffered(reading: "itemSpec(\(value))", members: members, declarations: declarations), value)
        }
    }

    func testCachedFixReadsMembersOfTheArgumentType() {
        let declarations = """
        enum Tab: Hashable { case home, item(Int), list([Int]); static let main = Tab.home; static var last = Tab.home }
        let tabSpec = ViewModelSpecWithArg<Child, Tab>(builder: { _ in Child() }, key: { $0 })
        let typedSpec: ViewModelSpecWithArg<Child, Tab> = .init(builder: { _ in Child() })
        let nameSpec = ViewModelSpecWithArg<Child, String>(builder: { _ in Child() }, key: { AnyHashable("name-\\($0)") })
        let inferredSpec = ViewModelSpecWithArg(builder: { (id: Int) in Child() }, key: { id in ["a", id] as [AnyHashable] })
        let pairSpec = ViewModelSpecWithArg2<Child, Tab, Int>(builder: { _, _ in Child() }, key: { ["pair", $0, $1] as [AnyHashable] })
        let optionalSpec = ViewModelSpecWithArg<Child, Int>(builder: { _ in Child() }, key: nil)
        let makeSpec: (Int) -> ViewModelSpec<Child> = { ViewModelSpec(key: $0) { Child() } }
        var pageSpec: ViewModelSpecWithArg<Child, Tab> { .init(builder: { _ in Child() }, key: { $0 }) }
        var plainSpec: ViewModelSpecWithArg<Child, Int> { ViewModelSpecWithArg(builder: { _ in Child() }, key: { $0 }) }
        """
        for spec in ["tabSpec(.home)", "tabSpec(.item(1))", "tabSpec(Tab.item(1))", "tabSpec(.list([1, 2]))", "tabSpec(.main)",
                     "tabSpec(isMain ? .home : .main)", "nameSpec(\"a\")", "nameSpec(\"a-\\(isMain)\")", "nameSpec(String(isMain))",
                     "inferredSpec(1)", "pairSpec(.home, 1)", "optionalSpec(1)", "pageSpec(.home)", "plainSpec(1)"] {
            XCTAssertTrue(getterIsOffered(reading: spec, members: "let isMain = true", declarations: declarations), spec)
        }
        for spec in ["tabSpec(.last)", "tabSpec(.missing)", "tabSpec(.item(page))", "tabSpec(.make(1))", "nameSpec(.home)", "inferredSpec(.home)",
                     "nameSpec(\"a-\\(page)\")", "nameSpec(String { \"a\" })", "nameSpec(String(.home))", "makeSpec(1)",
                     "typedSpec(.home) { 1 }"] {
            XCTAssertFalse(getterIsOffered(reading: spec, members: "var page = 1", declarations: declarations), spec)
        }
    }

    func testCachedFixNeedsAKeyThatFollowsFromTheArguments() {
        func offered(_ key: String) -> Bool {
            getterIsOffered(reading: "userSpec(user, 1)", members: "let user: User", declarations: """
            struct User { var id: Int }
            enum Env { static var user = ""; static let app = "app" }
            let userSpec = ViewModelSpecWithArg2<Child, User, Int>(builder: { _, _ in Child() }, key: \(key))
            """)
        }
        for key in ["{ \"\\($0.id)-\\($1)\" }", "{ user, page in user.id + page }", "{ (user: User, page: Int) in return user.id + page }",
                    "{ user, _ in \"\\(Env.app)-\\(user.id)\" }"] {
            XCTAssertTrue(offered(key), key)
        }
        for key in ["{ \"\\(Env.user)-\\($0.id)\" }", "{ user, page in log(); return page }", "{ _, _ in UUID() }", "makeKey", "\\.id",
                    "{ user, _ in user.name }"] {
            XCTAssertFalse(offered(key), key)
        }
    }

    // MARK: Uses of the property

    func testCachedFixNeedsAPropertyThatNothingSets() {
        for use in ["child = replacement", "self.child = replacement", "host.child = replacement", "self?.child = replacement",
                    "(child, count) = (replacement, 1)", "swap(&child, &replacement)", "try await child = load()",
                    "try? (child, count) = load()", "self.child! = replacement", "publisher.assign(to: \\.child, on: self)",
                    "publisher.assign(to: \\Host.child, on: self)", "update(\\Host.page.child, replacement)", "Editor(child: $host.child)",
                    "let host = Host(); host.child = replacement", "let host = make() as! Host; host.child = replacement",
                    "if let host = page as? Host { host.child = replacement }", "guard let self else { return }; self.child = replacement",
                    "guard let strong = self else { return }; strong.child = replacement", "all.forEach { $0.child = replacement }",
                    "for host in all { host.child = replacement }", "Host.shared.child = replacement", "make().child = replacement"] {
            XCTAssertFalse(getterIsOffered(members: "static let shared = Host(); func use() { \(use) }"), use)
        }
        for use in ["child.name = replacement", "let child = replacement", "var child = other; child = replacement",
                    "count = child.count", "if var child = other { child = replacement }", "for var child in all { child = replacement }",
                    "show(child == other)", "show(child ~= other)", "show(all.map(\\.child), ForEach(all, id: \\.child))", "show(\\Host.child.name)",
                    "let page = Page(); page.child = replacement", "let page = make() as! Page; page.child = replacement",
                    "if let page = given as? Page { page.child = replacement }", "guard let page else { return }; page.child = replacement",
                    "page.child = replacement", "self.page.child = replacement", "Page.shared.child = replacement", "label.child = replacement",
                    "publisher.assign(to: \\Page.child, on: page)", "Editor(child: $page.child)", "Editor(child: $child)",
                    "let page: Page = make(); page.next!.child = replacement", "UILabel().child = replacement", "Page.self.child = replacement"] {
            XCTAssertTrue(getterIsOffered(members: "var page: Page?; let label = UILabel(); func use() { \(use) }",
                                          declarations: "class Page { static let shared = Page(); let next: Page?; var child: Child? }"), use)
        }
    }

    func testCachedFixNeedsAPropertyThatNeedsNoSetter() {
        let property = "lazy var child = binding.read(childSpec)"
        for declaration in ["protocol Hosting: AnyObject { var child: Child { get set } }; extension Host: Hosting {}",
                            "class Sub: Host { override var child: Child { didSet { log() } } }",
                            "class Sub: Host { func change() { child = other } }",
                            "class Sub: Host { func change() { super.child = other } }",
                            "protocol Hosting: AnyObject {}; extension Host: Hosting {}; func change(_ host: any Hosting) { host.child = other }",
                            "class Page<Value> { let value: Value; func change() { value.child = other } }",
                            "typealias Alias = Host; func change(_ host: Alias) { host.child = other }"] {
            XCTAssertFalse(getterIsOffered(property, declarations: declaration), declaration)
        }
        for declaration in ["protocol Hosting: AnyObject { var child: Child { get } }; extension Host: Hosting {}",
                            // Nothing says that these are about the host.
                            "protocol Hosting: AnyObject { var child: Child { get set } }",
                            "class Page { var child: Child?; init(child: Child) { self.child = child }; func change() { child = nil } }",
                            "class PageTests: XCTestCase { var child: Child!; override func setUp() { child = make() } }",
                            "class Other { func change(child: Child) { show(child: child) } }"] {
            XCTAssertTrue(getterIsOffered(property, declarations: declaration), declaration)
        }
        XCTAssertFalse(getterIsOffered("lazy var `default` = binding.read(childSpec)", members: "func use() { self.default = other }"))
        XCTAssertTrue(getterIsOffered("lazy var `default` = binding.read(childSpec)", members: "func use() { show(self.default) }"))
        XCTAssertFalse(getterIsOffered("", declarations: "var child = appBinding.read(childSpec); func use() { child = other }"))
        XCTAssertFalse(getterIsOffered("static var child = appBinding.read(childSpec)", declarations: "func use() { Host.child = other }"))
        // Code that does not compile must not keep the lint busy.
        XCTAssertTrue(getterIsOffered(property, declarations: """
        class Loop { let a = Loop.shared.b; static let shared = Loop.shared.a; let b = Loop.shared.a; func use() { a.name = 1 } }
        """))
    }

    func testAPrivatePropertyIsOnlyUsedInItsFile() {
        let change = "func change(_ host: Host) { host.child = other }"
        XCTAssertFalse(getterIsOffered(context: change))
        XCTAssertTrue(getterIsOffered("private lazy var child = binding.read(childSpec)", context: change))
        XCTAssertFalse(getterIsOffered("private(set) lazy var child = binding.read(childSpec)", context: change))
        XCTAssertFalse(getterIsOffered("fileprivate lazy var child = binding.read(childSpec)", declarations: change))
    }

    func testCachedFixIsNotOfferedForWhatCleanupUses() {
        // Nothing can be resolved there.
        for cleanup in ["override func dispose() { child.stop() }", "override func onDispose() { self.child.stop() }",
                        "deinit { child.stop() }", "func start() { addDispose { [weak self] in self?.child.stop() } }",
                        "func start() { model.addDispose({ self.child.stop() }) }",
                        "func start() { addDispose { [weak self] in guard let strong = self else { return }; strong.child.stop() } }",
                        "override func dispose() { stopAll() }; func stopAll() { all.forEach { $0.stop() } }; var all: [Child] { [child] }",
                        "override func dispose() { Self.stop(self) }; static func stop(_ host: Host) { host.child.stop() }",
                        "override func dispose() { stopAll(self) }", "deinit { onStop?() }; func start() { onStop = { [child] in child.stop() } }",
                        "func start() { addDispose(stop) }; func stop() { child.stop() }",
                        "deinit { cleanups.forEach { $0() } }; func start() { self.cleanups.append { [weak self] in self?.child.stop() } }",
                        "deinit { cleanups.forEach { $0() } }; func start() { cleanups.insert({ [child] in child.stop() }, at: 0) }"] {
            XCTAssertFalse(getterIsOffered(members: cleanup, declarations: "func stopAll(_ host: Host) { host.child.stop() }"), cleanup)
        }
        XCTAssertFalse(getterIsOffered(declarations: "class Sub: Host { deinit { child.stop() } }"))
        XCTAssertFalse(getterIsOffered(declarations: "class Stopper { unowned let host: Host; deinit { host.child.stop() } }"))
        for use in ["override func dispose() { page.child.stop() }", "func dispose(_ child: Child) { child.stop() }",
                    "func stopAll() { child.stop() }", "override func dispose() { page.stop() }; func stop() { child.stop() }",
                    "override func dispose() { onStop = nil }; func start() { onStop = { [child] in child.stop() } }",
                    "deinit { pages.removeAll() }; func start() { pages.append(child) }"] {
            XCTAssertTrue(getterIsOffered(members: "let page: Page; " + use), use)
        }
        // Other types can have functions of the same name.
        XCTAssertTrue(getterIsOffered(members: "func stop() { child.stop() }", declarations: """
        class Page { let child: Child; func stop() {}; override func dispose() { stop(); child.stop() } }
        """))
        // The binding of a static property does not depend on an object.
        XCTAssertTrue(getterIsOffered("static let child = appBinding.read(childSpec)", members: "deinit { Self.child.stop() }"))
    }

    func testCachedFixIsNotOfferedForWhatAViewModelCanUseAfterItsDisposal() {
        let property = "lazy var child = viewModelBinding.read(childSpec)"
        for use in ["func load() async { await fetch(); child.save() }", "func load() async throws { try await fetch(); self.child.save() }",
                    "func load() async { if await isReady() { child.save() } }", "func load() async { await fetch(); saveAll() }; func saveAll() { child.save() }",
                    "func load() async { for page in pages { child.save(page); await fetch() } }",
                    "func load() async { while isOpen { child.save(); await fetch() } }",
                    "func load() async { repeat { child.save(); await fetch() } while isOpen }",
                    "func load() async { for await page in pages { child.save(page) } }",
                    "func load() { Task { child.save() } }", "func load() { Task.detached { [weak self] in await self?.child.save() } }",
                    "func load() { launch { [weak self] in await fetch(); self?.child.save() } }",
                    "func load() { fetch { self.child.save() } }", "func load() { fetch(then: { [self] in child.save() }) }"] {
            for host in ["class Host: ViewModel", "class Host: StateViewModel<Int>", "class Host: BaseViewModel", "class Host: Base"] {
                XCTAssertFalse(getterIsOffered(property, in: host, members: use, declarations: "class Base: Imported.BaseViewModel {}"), host + use)
            }
            // The binding of any other host lives as long as the host.
            XCTAssertTrue(getterIsOffered(property, in: "class Host: UIViewController", members: use), use)
            XCTAssertTrue(getterIsOffered(in: "class Host: ViewModel", members: use), use)
        }
        for use in ["func load() async { let page = await child.load(); show(page) }", "func load() async { child.save(); await fetch() }",
                    "func load() async { await fetch(child) }", "func load() { child.save() }",
                    "func load() { Task { await fetch() }; child.save() }",
                    "func load() { fetch { [weak self] in self?.child.save() } }", "func load() { fetch { [unowned self] in child.save() } }",
                    "func load() async { func save() async { await fetch() }; child.save() }",
                    "func load() async { for page in pages { show(page) }; child.save(); await fetch() }"] {
            XCTAssertTrue(getterIsOffered(property, in: "class Host: ViewModel", members: use), use)
        }
    }

    // MARK: Types

    func testCachedFixNeedsAnAnnotationThatWorksForAGetter() {
        let declarations = """
        class Page<Item>: ViewModel {}
        protocol Service { var name: String { get }; func start() }
        extension Service { func log() {} }
        protocol MutableService { var name: String { get set } }
        protocol ResettableService: Base {}
        protocol Base { mutating func reset() }
        protocol ExtendedService {}
        extension ExtendedService { var name: String { get { "" } set {} } }
        protocol BoundService: AnyObject { var name: String { get set } }
        protocol ViewModelService: ViewModel { var name: String { get set } }
        """
        for type in ["Child", "Child?", "Child!", "Imported", "Imported.Child", "Page<Int>", "Service", "any Service", "(any Service)?",
                     "any BoundService", "BoundService", "any ViewModelService"] {
            XCTAssertTrue(getterIsOffered("lazy var child: \(type) = binding.read(childSpec)", declarations: declarations), type)
        }
        for type in ["Page", "any MutableService", "MutableService", "any ResettableService", "any ExtendedService", "any ImportedService",
                     "some ImportedService", "any Service & Sendable", "[Child]"] {
            XCTAssertFalse(getterIsOffered("lazy var child: \(type) = binding.read(childSpec)", declarations: declarations), type)
        }
    }

    func testFixesLookAtTheRestOfThePackage() {
        XCTAssertFalse(getterIsOffered(context: "extension Host { func replace(by other: Child) { child = other } }"))
        // Another target can have types and specs of the same name.
        XCTAssertTrue(getterIsOffered(context: "class Child {}; let childSpec = 1; class Host { var binding: Int { 1 } }"))
        let property = "lazy var child = binding.read(itemSpec(route.id))"
        XCTAssertFalse(getterIsOffered(property, members: "let route: Route"))
        XCTAssertTrue(getterIsOffered(property, members: "let route: Route", context: "struct Route { let id: Int }"))
        XCTAssertEqual(fixed("""
        class Child: ViewModel {}
        let authSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        """, context: "let auth = ViewModelSpec<Child>(key: \"auth\") { Child() }"), """
        class Child: ViewModel {}
        let authSpec = ViewModelSpec<Child>(key: "auth2", aliveForever: true) { Child() }
        """)
        let other = ScannerSource(path: "/Other.swift", text: "let spec = ViewModelSpec<Child>(aliveForever: true) { Child() }")
        XCTAssertEqual(ViewModelLint.fix([], context: [other]).report.warnings, [])
        XCTAssertEqual(ViewModelLint.fix([], context: [other]).changed.map(\.text), [])
    }

    func testAFixReportsWhatABuildDoes() {
        // A build does not see that the base class of another target is a ViewModel.
        let source = ScannerSource(path: "/Feature.swift", text: "class Child: Base {}; let child = Child(); class Page: ViewModel {}; let page = Page()")
        let context = ScannerSource(path: "/Other.swift", text: "class Base: ViewModel {}; class Page {}")
        XCTAssertEqual(ViewModelLint.fix([source], context: [context]).report.warnings, ViewModelLint.scan([source]).warnings)
        XCTAssertEqual(ViewModelLint.scan([source]).warnings.count, 1)
    }

    func testCachedFixWritesATypeThatMeansTheSameAtTheProperty() {
        XCTAssertEqual(fixed("""
        enum Feature {
            class Child: ViewModel {}
            class Page<Item>: ViewModel {}
            static let childSpec = ViewModelSpec<Child> { Child() }
            static let pageSpec = ViewModelSpec<Page<Child>> { Page() }
        }
        final class Host {
            let binding = ViewModelBinding()
            lazy var child = binding.read(Feature.childSpec)
            lazy var imported = binding.read(importedSpec)
            lazy var page = binding.read(Feature.pageSpec)
            lazy var item = binding.read(itemSpec("a"))
            lazy var forced = binding.read(forcedSpec)
            lazy var inline = binding.read(ViewModelSpec<Feature.Child>.init { Feature.Child() })
        }
        let importedSpec: ViewModelSpec<Imported.Session> = .init { fatalError() }
        let itemSpec = ViewModelSpecWithArg<Feature.Child, String>(builder: { _ in Feature.Child() })
        let forcedSpec: ViewModelSpec<Feature.Child>! = .init { Feature.Child() }
        """), """
        enum Feature {
            class Child: ViewModel {}
            class Page<Item>: ViewModel {}
            static let childSpec = ViewModelSpec<Child> { Child() }
            static let pageSpec = ViewModelSpec<Page<Child>> { Page() }
        }
        final class Host {
            let binding = ViewModelBinding()
            var child: Feature.Child { binding.read(Feature.childSpec) }
            var imported: Imported.Session { binding.read(importedSpec) }
            lazy var page = binding.read(Feature.pageSpec)
            var item: Feature.Child { binding.read(itemSpec("a")) }
            var forced: Feature.Child { binding.read(forcedSpec) }
            var inline: Feature.Child { binding.read(ViewModelSpec<Feature.Child>.init { Feature.Child() }) }
        }
        let importedSpec: ViewModelSpec<Imported.Session> = .init { fatalError() }
        let itemSpec = ViewModelSpecWithArg<Feature.Child, String>(builder: { _ in Feature.Child() })
        let forcedSpec: ViewModelSpec<Feature.Child>! = .init { Feature.Child() }
        """)
    }

    func testCachedFixNeedsATypeThatIsVisibleAtTheProperty() {
        for (declaration, value) in [
            ("extension ViewModelSpec where T: Startable { static var standard: ViewModelSpec<T> { ViewModelSpec<T> { T() } } }",
             "ViewModelSpec<Child>.standard"),
            ("enum Specs<VM: ViewModel> { static var shared: ViewModelSpec<VM> { ViewModelSpec<VM> { VM() } } }", "Specs<Child>.shared"),
            ("enum Box<Item> { class Page: ViewModel {}; static var spec: ViewModelSpec<Page> { ViewModelSpec<Page> { Page() } } }",
             "Box<Int>.spec"),
            ("enum Feature { typealias Model = Child; static let spec = ViewModelSpec<Model> { Model() } }", "Feature.spec"),
            ("typealias Model = Child; let spec = ViewModelSpec<Model> { Model() }", "spec"),
            ("let spec = ViewModelSpec<Page<Child>> { Page() }; extension Host { class Child {} }", "spec")
        ] {
            XCTAssertFalse(getterIsOffered("lazy var child = binding.read(\(value))", declarations: declaration), declaration)
        }
        XCTAssertEqual(fixed("""
        let pageSpec = ViewModelSpec<Page<Child, [Item]>> { Page() }
        final class Host<Item> {
            let binding = ViewModelBinding()
            let modelSpec = ViewModelSpec<Model<Item>> { Model() }
            lazy var page = binding.read(pageSpec)
            lazy var model = binding.read(modelSpec)
        }
        """), """
        let pageSpec = ViewModelSpec<Page<Child, [Item]>> { Page() }
        final class Host<Item> {
            let binding = ViewModelBinding()
            let modelSpec = ViewModelSpec<Model<Item>> { Model() }
            lazy var page = binding.read(pageSpec)
            var model: Model<Item> { binding.read(modelSpec) }
        }
        """)
    }

    // MARK: - Key fix

    func testKeyFixGivesSpecsOfOneTypeDifferentKeys() {
        XCTAssertEqual(fixed("""
        class Child: ViewModel {}
        class Other: ViewModel {}
        enum A { static let spec = ViewModelSpec<Child>(aliveForever: true) { Child() } }
        enum B { static let spec = ViewModelSpec<Child>(aliveForever: true) { Child() } }
        enum C { static let spec = ViewModelSpec<Other>(aliveForever: true) { Other() } }
        enum D { static let spec = ViewModelSpec(aliveForever: true) { Child() } }
        let taken = ViewModelSpec<Child>(key: "session") { Child() }
        let session = ViewModelSpec<Child>(aliveForever: true) { Child() }
        let byArgument = ViewModelSpecWithArg<Child, String>(builder: { _ in Child() }, key: { "user-\\($0)" })
        let userSpec = ViewModelSpecWithArg<Child, String>(builder: { _ in Child() }, aliveForever: { _ in true })
        """), """
        class Child: ViewModel {}
        class Other: ViewModel {}
        enum A { static let spec = ViewModelSpec<Child>(key: "spec", aliveForever: true) { Child() } }
        enum B { static let spec = ViewModelSpec<Child>(key: "spec2", aliveForever: true) { Child() } }
        enum C { static let spec = ViewModelSpec<Other>(key: "spec", aliveForever: true) { Other() } }
        enum D { static let spec = ViewModelSpec(key: "spec3", aliveForever: true) { Child() } }
        let taken = ViewModelSpec<Child>(key: "session") { Child() }
        let session = ViewModelSpec<Child>(key: "session2", aliveForever: true) { Child() }
        let byArgument = ViewModelSpecWithArg<Child, String>(builder: { _ in Child() }, key: { "user-\\($0)" })
        let userSpec = ViewModelSpecWithArg<Child, String>(builder: { _ in Child() }, key: { "user2-\\($0)" }, aliveForever: { _ in true })
        """)
    }

    func testKeyFixComparesTypesByTheirName() {
        XCTAssertEqual(fixed("""
        let taken = ViewModelSpec(key: "auth") { makeSession() }
        enum A { static let authSpec = ViewModelSpec<Child>(aliveForever: true) { Child() } }
        enum B { static let pageSpec = ViewModelSpec<Feature.Page<Int>>(aliveForever: true) { .init() } }
        enum C { static let pageSpec = ViewModelSpec<Page<String>>(aliveForever: true) { .init() } }
        enum D { static let pageSpec = ViewModelSpec(aliveForever: true) { makePage() } }
        func register() { use(ViewModelSpec<Page<Int>>(aliveForever: true) { .init() }) }
        """), """
        let taken = ViewModelSpec(key: "auth") { makeSession() }
        enum A { static let authSpec = ViewModelSpec<Child>(key: "auth2", aliveForever: true) { Child() } }
        enum B { static let pageSpec = ViewModelSpec<Feature.Page<Int>>(key: "page", aliveForever: true) { .init() } }
        enum C { static let pageSpec = ViewModelSpec<Page<String>>(key: "page2", aliveForever: true) { .init() } }
        enum D { static let pageSpec = ViewModelSpec(key: "page3", aliveForever: true) { makePage() } }
        func register() { use(ViewModelSpec<Page<Int>>(key: "page4", aliveForever: true) { .init() }) }
        """)
    }

    func testKeyFixLeavesOutNamesThatCanBeAKeyElsewhere() {
        XCTAssertEqual(addedKeys("""
        class Child: ViewModel {}
        class Other: ViewModel {}
        typealias Alias = Child
        enum Names { static let guest = "guest" }
        enum Keys: String { case admin, `default`; var title: String { rawValue } }
        enum CodingKeys: String, CodingKey { case plain }
        final class PaymentFactory: ViewModelFactory { func key() -> AnyHashable? { "payment" } }
        let user = ViewModelSpec<Child>(key: "user-guest") { Child() }
        let others = ViewModelSpec<Other>(key: "other") { Other() }
        let aliased = ViewModelSpec<Alias>(key: "aliased") { Alias() }
        let guestSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        let adminSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        let defaultSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        let paymentSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        let plainSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        let otherSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        let aliasedSpec = ViewModelSpec<Other>(aliveForever: true) { Other() }
        let userSpec = ViewModelSpecWithArg<Child, String>(builder: { _ in Child() }, aliveForever: { _ in true })
        enum Shared { static let userSpec = ViewModelSpec<Child>(aliveForever: true) { Child() } }
        """), ["\"guest2\"", "\"admin2\"", "\"default2\"", "\"payment2\"", "\"plain\"", "\"other\"", "\"aliased2\"",
               "{ \"user2-\\($0)\" }", "\"user\""])
    }

    func testKeyFixLeavesOutNamesThatOnlyBecomeAKeyLater() {
        XCTAssertEqual(addedKeys("""
        class Child: ViewModel {}
        enum Tab { case cart, home(Int) }
        enum Specs {
            static var auth: ViewModelSpec<Child> { ViewModelSpec(key: #function) { Child() } }
            static let tab = ViewModelSpec<Child>(key: "\\(Tab.cart)") { Child() }
            static let location = ViewModelSpec<Child>(key: #fileID) { Child() }
        }
        let authSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        let cartSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        let homeSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        let locationSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        """, context: "enum Tab { case other }"), ["\"auth2\"", "\"cart2\"", "\"home2\"", "\"location\""])
    }

    func testKeyFixLooksAtEveryFile() {
        let sources = [
            ScannerSource(path: "/A.swift", text: "let a = ViewModelSpec<Child>(key: \"auth\") { Child() }"),
            ScannerSource(path: "/B.swift", text: """
            class Child: ViewModel {}
            enum First { static let authSpec = ViewModelSpec<Child>(aliveForever: true) { Child() } }
            """),
            ScannerSource(path: "/C.swift",
                          text: "enum Second { static let authSpec = ViewModelSpec<Child>(aliveForever: true) { Child() } }")
        ]
        let texts = ViewModelLint.fix(sources).changed.map(\.text)
        XCTAssertEqual(texts.count, 2)
        XCTAssertTrue(texts.first?.contains("key: \"auth2\"") == true, "\(texts)")
        XCTAssertTrue(texts.last?.contains("key: \"auth3\"") == true, "\(texts)")
    }

    func testKeyFixIsNotOfferedForASpecThatUsesItsScope() {
        for body in ["func make(id: String) -> ViewModelSpec<Child> { ViewModelSpec<Child>(aliveForever: true) { Child(id: id) } }",
                     "static func make(id: String) { use(ViewModelSpec<Child>(aliveForever: true) { Child(id: id) }) }",
                     "func make(logger: Logger) { use(ViewModelSpec<Child>(aliveForever: true) { Child(log: logger) }) }",
                     "func make() { let id = 1; use(ViewModelSpec<Child>(aliveForever: true) { Child(id: id) }) }",
                     "func make() { if let id = found { use(ViewModelSpec<Child>(aliveForever: true) { Child(id: id) }) } }",
                     "func make() { for logger in all { use(ViewModelSpec<Child>(aliveForever: true) { Child(log: logger) }) } }",
                     "func make() { all.forEach { logger in use(ViewModelSpec<Child>(aliveForever: true) { Child(log: logger) }) } }",
                     "func make() { all.forEach { (logger: Logger) in use(ViewModelSpec<Child>(aliveForever: true) { Child(log: logger) }) } }",
                     "var spec: ViewModelSpec<Child> { ViewModelSpec<Child>(aliveForever: true) { Child(id: userID) } }",
                     "lazy var spec = ViewModelSpec<Child>(aliveForever: true) { Child(id: self.userID) }",
                     "lazy var spec = ViewModelSpec<Child>(aliveForever: true) { [unowned self] in Child(host: self) }",
                     "let spec = ViewModelSpec<Child>(aliveForever: true) { makeChild() }",
                     // What another instance, closure, subclass or generic type has instead.
                     "func make() { ids.map { ViewModelSpec<Child>(tag: $0, aliveForever: true) { Child() } } }",
                     "func make() { ids.map { ViewModelSpec<Child>(aliveForever: true) { [id = $0] in Child(id: id) } } }",
                     "func make(id: Int) { use(ViewModelSpec<Child>(aliveForever: true) { [id] in Child(id: id) }) }",
                     "func make(id: Int) { use(ViewModelSpec<Child>(aliveForever: true) { let id = id; return Child(id: id) }) }",
                     "lazy var spec = ViewModelSpec<Child>(aliveForever: true) { Child(isOn: $isOn) }",
                     "class var spec: ViewModelSpec<Child> { ViewModelSpec<Child>(aliveForever: true) { Child(root: Self.root) } }",
                     "func make<F: Feature>(_: F.Type) { use(ViewModelSpec<Child>(aliveForever: true) { Child(root: F.root) }) }",
                     "func make<F: Feature>(_: F.Type) { use(ViewModelSpec<Child>(aliveForever: true) { Child(Page<F>()) }) }",
                     "var spec: ViewModelSpec<Child> { ViewModelSpec<Child>(aliveForever: true) { Child(root: Root()) } }",
                     "func make(ID: Int) -> ViewModelSpec<Child> { ViewModelSpec<Child>(aliveForever: true) { Child(id: ID) } }",
                     // Also what the class inherits, although there is a global one as well.
                     "var spec: ViewModelSpec<Child> { ViewModelSpec<Child>(tag: title, aliveForever: true) { Child() } }"] {
            assertUnfixed("""
            class Child: ViewModel {}
            let logger = Logger()
            let title = ""
            protocol Feature { associatedtype Root }
            class Base { var title = "" }
            final class Host: Base {
                let userID = ""
                \(body)
            }
            """, .aliveForeverKey)
        }
    }

    func testKeyFixIsNotOfferedForAStaticMemberThatOtherTypesHaveAsWell() {
        func offered(_ type: String, _ value: String) -> Bool {
            fixed("""
            class Child: ViewModel {}
            let title = "title"
            \(type) {
                static var root: String { "root" }
                class var shared: String { "shared" }
                static var spec: ViewModelSpec<Child> { ViewModelSpec<Child>(aliveForever: true) { Child(root: \(value)) } }
            }
            """) != nil
        }
        for type in ["protocol Feature {}; extension Feature", "enum Box<Item>", "enum Box<Item> { enum Specs {} }; extension Box.Specs",
                     "extension ImportedFeature"] {
            XCTAssertFalse(offered(type, "root"), type)
            XCTAssertTrue(offered(type, "title"), type)
        }
        XCTAssertTrue(offered("class Host", "root"))
        XCTAssertFalse(offered("class Host", "shared"))
        XCTAssertFalse(offered("class Host", "Self.root"))
    }

    func testKeyFixIsOfferedForASpecThatUsesNothingOfItsScope() {
        for body in ["func make() { use(ViewModelSpec<Child>(aliveForever: true) { let api = API(); return Child(api: api) }) }",
                     "static let spec = ViewModelSpec<Child>(aliveForever: true) { makeChild() }",
                     "let spec = ViewModelSpec<Child>(aliveForever: true) { Child(api: .shared, session: Session.current, log: logger) }",
                     "let spec = ViewModelSpec<Child>(aliveForever: true) { [logger] in Child(log: logger, page: Page<Int>()) }",
                     "let spec = ViewModelSpecWithArg<Child, String>(builder: { Child(id: $0) }, aliveForever: { _ in true })"] {
            let source = """
            class Child: ViewModel {}
            let logger = Logger()
            final class Host {
                \(body)
            }
            """
            XCTAssertEqual(fixed(source)?.contains("key: "), true, body)
        }
    }

    func testKeyFixNeedsArgumentsThatAKeyCanTellApart() {
        XCTAssertEqual(fixed("""
        class Child: ViewModel {}
        let pairSpec = ViewModelSpecWithArg2<Child, String, Int>(builder: { _, _ in Child() }, aliveForever: { _, _ in true })
        let typed: ViewModelSpecWithArg<Child, UUID> = .init(builder: { _ in Child() }, aliveForever: { _ in true })
        """), """
        class Child: ViewModel {}
        let pairSpec = ViewModelSpecWithArg2<Child, String, Int>(builder: { _, _ in Child() }, key: { ["pair", $0, $1] as [AnyHashable] }, aliveForever: { _, _ in true })
        let typed: ViewModelSpecWithArg<Child, UUID> = .init(builder: { _ in Child() }, key: { "typed-\\($0)" }, aliveForever: { _ in true })
        """)
        assertUnfixed("""
        class Child: ViewModel {}
        let model = ViewModelSpecWithArg<Child, Model>(builder: { _ in Child() }, aliveForever: { _ in true })
        let optional = ViewModelSpecWithArg<Child, String?>(builder: { _ in Child() }, aliveForever: { _ in true })
        let inferred = ViewModelSpecWithArg(builder: { (_: String) in Child() }, aliveForever: { _ in true })
        struct Character { var name = "" }
        let own = ViewModelSpecWithArg<Child, Character>(builder: { _ in Child() }, aliveForever: { _ in true })
        """, .aliveForeverKey, count: 4)
    }

    func testKeyFixKeepsCommentsAndLayout() {
        XCTAssertEqual(fixed("""
        class Child: ViewModel {}
        let userSpec = ViewModelSpecWithArg<Child, String>(
            builder: { _ in Child() }, // after

            // Signed-in users only.
            aliveForever: { _ in true }
        )
        let plainSpec = ViewModelSpec<Child>(
            // Kept.
            aliveForever: true
        ) { Child() }
        let inlineSpec = ViewModelSpec<Child>(/* kept */ aliveForever: true) { Child() }
        let taggedSpec = ViewModelSpec<Child>(tag: "t", aliveForever: true) { Child() }
        let trailing = ViewModelSpecWithArg<Child, Int> { _ in Child() } key: { _ in nil } aliveForever: { _ in true }
        """), """
        class Child: ViewModel {}
        let userSpec = ViewModelSpecWithArg<Child, String>(
            builder: { _ in Child() }, // after

            key: { "user-\\($0)" },
            // Signed-in users only.
            aliveForever: { _ in true }
        )
        let plainSpec = ViewModelSpec<Child>(
            key: "plain",
            // Kept.
            aliveForever: true
        ) { Child() }
        let inlineSpec = ViewModelSpec<Child>(/* kept */ key: "inline", aliveForever: true) { Child() }
        let taggedSpec = ViewModelSpec<Child>(key: "tagged", tag: "t", aliveForever: true) { Child() }
        let trailing = ViewModelSpecWithArg<Child, Int> { _ in Child() } key: { "trailing-\\($0)" } aliveForever: { _ in true }
        """)
    }

    func testKeyFixKeepsWindowsLineEndings() {
        XCTAssertEqual(
            fixed("class Child: ViewModel {}\r\nlet a = ViewModelSpec<Child>(\r\n    aliveForever: true\r\n) { Child() }"),
            "class Child: ViewModel {}\r\nlet a = ViewModelSpec<Child>(\r\n    key: \"a\",\r\n    aliveForever: true\r\n) { Child() }")
    }

    func testKeyFixUsesOnlyTheLettersOfAnEscapedOrPrivateName() {
        XCTAssertEqual(fixed("""
        class Child: ViewModel {}
        let `default` = ViewModelSpec<Child>(aliveForever: true) { Child() }
        private let _authSpec = ViewModelSpec<Child>(aliveForever: true) { Child() }
        """), """
        class Child: ViewModel {}
        let `default` = ViewModelSpec<Child>(key: "default", aliveForever: true) { Child() }
        private let _authSpec = ViewModelSpec<Child>(key: "auth", aliveForever: true) { Child() }
        """)
    }

    // MARK: - Applying fixes

    func testFixesThatOverlapAreAllAppliedAtOnce() {
        XCTAssertEqual(fixed("""
        class Child: ViewModel {}
        final class Host {
            let binding = ViewModelBinding()
            lazy var child = binding.read(ViewModelSpec<Child>(aliveForever: true) { Child() })
        }
        """), """
        class Child: ViewModel {}
        final class Host {
            let binding = ViewModelBinding()
            var child: Child { binding.read(ViewModelSpec<Child>(key: "child", aliveForever: true) { Child() }) }
        }
        """)
    }

    func testASourceThatIsNamedTwiceIsScannedOnce() throws {
        let invocation = try ScannerInvocation(arguments: ["--lint", "--fix", "/A.swift", "/B.swift", "/x/../A.swift"])
        XCTAssertEqual(invocation.sources, ["/A.swift", "/B.swift"])

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (file, link) = (folder.appendingPathComponent("A.swift"), folder.appendingPathComponent("Link.swift"))
        try "".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let linked = try ScannerInvocation(arguments: ["--lint", "--fix", link.path, "--context", file.path, "/B.swift"])
        // It keeps the name under which the target has it.
        XCTAssertEqual(linked.sources, [link.standardizedFileURL.path])
        XCTAssertEqual(linked.context, ["/B.swift"])
    }

    func testOnlyAFixHasContext() {
        XCTAssertThrowsError(try ScannerInvocation(arguments: ["--output", "/stamp", "--lint", "/A.swift", "--context", "/B.swift"]))
    }
}
