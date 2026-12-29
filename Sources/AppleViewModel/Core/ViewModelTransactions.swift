import Foundation

/// Identity-only key used as the stable default for one binding scope.
final class ViewModelPrivateKey: Hashable, @unchecked Sendable {
    static func == (lhs: ViewModelPrivateKey, rhs: ViewModelPrivateKey) -> Bool {
        lhs === rhs
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}

/// One run of a builder that returns a ViewModel.
///
/// The run can also use other ViewModels, or create a global one on the side.
/// Those outlive it, so its result does not apply to them.
@MainActor
final class ConstructionTransaction {
    /// Nested runs, outermost first.
    fileprivate static var running: [ConstructionTransaction] = []

    private static var started = 0

    /// The innermost running builder, or `nil` outside of one.
    static var active: ConstructionTransaction? { running.last }

    static func isConstructing(_ type: Any.Type) -> Bool {
        running.contains { $0.type == ObjectIdentifier(type) }
    }

    /// Later runs have a greater one.
    private let number: Int
    private let type: ObjectIdentifier
    private let typeName: String
    /// `nil` for an unkeyed ViewModel. Dropped with the end of the run, which a
    /// ViewModel created on the side refers to for as long as it lives.
    private var key: AnyHashable?
    private let builds: (AnyObject) -> Bool
    private var rollbacks: [() -> Void] = []
    private var completed = false
    private var failed = false

    fileprivate init<Value: AnyObject>(_ type: Value.Type, key: AnyHashable, isImplicit: Bool) {
        Self.started += 1
        self.number = Self.started
        self.type = ObjectIdentifier(type)
        self.typeName = String(describing: type)
        self.key = isImplicit ? nil : key
        self.builds = { $0 is Value }
    }

    fileprivate var description: String {
        key.map { "\(typeName)(\($0))" } ?? "\(typeName)(unkeyed)"
    }

    /// Whether starting `other` inside this run would never end.
    fileprivate func wouldRepeat(_ other: ConstructionTransaction) -> Bool {
        type == other.type && (other.key == nil || key == other.key)
    }

    /// Whether the builder is running and `object` is what it builds.
    func isBuilding(_ object: AnyObject) -> Bool { !completed && builds(object) }

    /// Whether the builder threw and `object` is what it was building.
    func hasFailedToBuild(_ object: AnyObject) -> Bool { failed && builds(object) }

    /// The innermost running builder that builds `object` and started after this run.
    func laterRun(building object: AnyObject) -> ConstructionTransaction? {
        Self.running.last { $0.number > number && $0.isBuilding(object) }
    }

    /// Nothing owns an object under construction. If its builder throws, only
    /// `rollback` releases what the object holds.
    func register(_ rollback: @escaping () -> Void) {
        guard !completed else { return }
        rollbacks.append(rollback)
    }

    fileprivate func commit() {
        completed = true
        rollbacks.removeAll()
        key = nil
    }

    fileprivate func rollback() {
        completed = true
        failed = true
        for callback in rollbacks.reversed() { callback() }
        rollbacks.removeAll()
        key = nil
    }
}

/// Runs one cache-miss builder. If it throws, what the object under construction
/// registered is released before the error escapes.
@MainActor
func runInViewModelConstruction<R, Value: AnyObject>(
    _ type: Value.Type,
    key: AnyHashable,
    isImplicit: Bool,
    body: () throws -> R
) throws -> R {
    let transaction = ConstructionTransaction(type, key: key, isImplicit: isImplicit)
    let lineage = ConstructionTransaction.running
    if lineage.contains(where: { $0.wouldRepeat(transaction) }) {
        let path = (lineage + [transaction]).map(\.description).joined(separator: " -> ")
        throw ViewModelError(
            "Circular ViewModel construction detected: \(path). "
                + "Unkeyed ViewModels are compared by type within the current construction lineage."
        )
    }

    ConstructionTransaction.running.append(transaction)
    defer { ConstructionTransaction.running.removeLast() }
    do {
        let result = try body()
        transaction.commit()
        return result
    } catch {
        transaction.rollback()
        throw error
    }
}

/// One synchronous propagation. Root bindings refresh after every notification
/// has been delivered, so that they read final values.
@MainActor
private final class ViewModelUpdateTransaction {
    /// A binding that made others refresh more often than this is cut off.
    /// Bindings that keep changing each other's state get there, and so does one
    /// that passes on each of more than this many steps of another.
    private static let maxCascades = 100

    private struct Request {
        let binding: ViewModelBinding
        /// Whether the binding refreshes even while it is paused.
        var isForced: Bool
    }

    private var requests: [Request] = []
    /// Where in `requests` a binding waits.
    private var waiting: [ObjectIdentifier: Int] = [:]
    /// How often each binding made others refresh.
    private var cascades: [ObjectIdentifier: Int] = [:]
    private var refreshing: ViewModelBinding?
    private var hasReportedLoop = false

    func request(_ binding: ViewModelBinding, isForced: Bool) {
        // A binding that changes state inside its own refresh already knows the
        // new values. Queueing it again would never settle.
        guard binding !== refreshing else { return }
        let identity = ObjectIdentifier(binding)
        if let index = waiting[identity] {
            if isForced { requests[index].isForced = true }
        } else {
            waiting[identity] = requests.count
            requests.append(Request(binding: binding, isForced: isForced))
        }
    }

    func flush() {
        // A refresh may change state another binding watches, which appends here.
        var next = 0
        while next < requests.count {
            let request = requests[next]
            next += 1
            let identity = ObjectIdentifier(request.binding)
            let caused = cascades[identity, default: 0]
            guard caused <= Self.maxCascades else {
                // It stays in `waiting`, so its later requests are ignored and the
                // loop ends, while bindings outside the loop still refresh.
                reportLoop()
                continue
            }
            waiting[identity] = nil
            guard !request.binding.isDisposed else { continue }
            let requested = requests.count
            refreshing = request.binding
            request.binding.refreshAfterPropagation(isForced: request.isForced)
            refreshing = nil
            // Counted per binding and only when others follow, so that neither a
            // long cascade that ends nor a binding that only watches is taken
            // for a cycle.
            if requests.count > requested { cascades[identity] = caused + 1 }
        }
    }

    private func reportLoop() {
        guard !hasReportedLoop else { return }
        hasReportedLoop = true
        reportViewModelError(
            ViewModelError(
                "Bindings kept changing each other's state from onUpdate: one of them made "
                    + "others refresh more than \(Self.maxCascades) times in a single "
                    + "propagation. Its further refreshes were dropped."
            ),
            type: .listener,
            context: "ViewModelBinding onUpdate error"
        )
    }
}

@MainActor private var activeUpdateTransaction: ViewModelUpdateTransaction?

/// Runs `body` in one propagation. A nested call joins the current one, so a root
/// binding refreshes once for a whole diamond graph.
@MainActor
func runInViewModelUpdateTransaction<R>(_ body: () throws -> R) rethrows -> R {
    if activeUpdateTransaction != nil { return try body() }
    let transaction = ViewModelUpdateTransaction()
    activeUpdateTransaction = transaction
    defer {
        transaction.flush()
        // Synchronous by design: a Task that a listener starts begins its own.
        activeUpdateTransaction = nil
    }
    return try body()
}

/// Refreshes `binding` once the current propagation has been delivered.
///
/// Further requests for a binding that already waits are merged into one. Outside of
/// a propagation the request is one of its own, and the refresh is over on return.
@MainActor
func requestViewModelBindingRefresh(_ binding: ViewModelBinding, isForced: Bool) {
    runInViewModelUpdateTransaction {
        activeUpdateTransaction?.request(binding, isForced: isForced)
    }
}
