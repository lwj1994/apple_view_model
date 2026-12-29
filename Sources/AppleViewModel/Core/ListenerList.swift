/// Callbacks in registration order. Looking one up and removing it take constant
/// time, because a shared ViewModel can have a listener per list cell.
///
/// Every registration has a token of its own. Registering one callback twice
/// takes two removals, and removing a token again changes nothing.
struct ListenerList<Callback> {
    private var callbacks: [Int: Callback] = [:]
    private var nextToken = 0

    /// What to deliver to, in order. A callback can remove one that comes after
    /// it, so look each token up when its turn comes.
    private(set) var tokens: [Int] = []

    var isEmpty: Bool { callbacks.isEmpty }

    subscript(token: Int) -> Callback? { callbacks[token] }

    mutating func add(_ callback: Callback) -> Int {
        let token = nextToken
        nextToken += 1
        callbacks[token] = callback
        tokens.append(token)
        return token
    }

    /// Returns the removed callback, so that it is released after this access
    /// has ended: it can own an object whose `deinit` removes another one.
    @discardableResult
    mutating func remove(_ token: Int) -> Callback? {
        let removed = callbacks.removeValue(forKey: token)
        if tokens.count > 2 * callbacks.count {
            tokens = tokens.filter { callbacks[$0] != nil }
        }
        return removed
    }

    /// Returns the removed callbacks for the same reason as `remove`.
    @discardableResult
    mutating func removeAll() -> [Int: Callback] {
        let removed = callbacks
        callbacks = [:]
        tokens = []
        return removed
    }
}
