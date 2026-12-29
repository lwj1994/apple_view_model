import Foundation

/// Contract for anything that can signal "pause delivery" / "resume delivery"
/// to a `PauseAwareController`. Equivalent to the Dart
/// `ViewModelBindingPauseProvider`.
///
/// Providers publish events on `pauseStateChanges`:
/// - `true` → the controller should start swallowing updates,
/// - `false` → the controller should flush any missed update and resume.
///
/// The simplest way to implement one is to subclass `BasePauseProvider` and
/// call `pause()` / `resume()` from your event source.
@MainActor
public protocol ViewModelBindingPauseProvider: AnyObject {
    /// Event stream consumed by `PauseAwareController`.
    var pauseStateChanges: AsyncStream<Bool> { get }

    /// Close underlying streams and release resources.
    func dispose()
}

/// Reference implementation that exposes an imperative `pause()` / `resume()`
/// interface.
///
/// A binding is paused, or has refreshed, before the call returns. If a listener
/// calls `resume()`, the refresh waits for the other listeners. Other consumers can
/// follow `pauseStateChanges`.
@MainActor
open class BasePauseProvider: ViewModelBindingPauseProvider {
    private var continuations: [UUID: AsyncStream<Bool>.Continuation] = [:]
    private var observers = ListenerList<(Bool) -> Void>()
    private var isPaused = false
    private var disposed = false

    public init() {}

    public var pauseStateChanges: AsyncStream<Bool> {
        AsyncStream<Bool> { [weak self] continuation in
            guard let self, !self.disposed else {
                continuation.finish()
                return
            }
            let id = UUID()
            self.continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.continuations.removeValue(forKey: id)
                }
            }
        }
    }

    /// Synchronous counterpart of `pauseStateChanges`. Returns a cancellation closure.
    func observe(_ onChange: @escaping (Bool) -> Void) -> () -> Void {
        let token = observers.add(onChange)
        return { [weak self] in self?.observers.remove(token) }
    }

    public func pause() { publish(true) }

    public func resume() { publish(false) }

    private func publish(_ isPaused: Bool) {
        guard !disposed else { return }
        self.isPaused = isPaused
        for continuation in continuations.values { continuation.yield(isPaused) }
        // An observer can pause or resume again. The ones after it then only see
        // the latest state, instead of ending with an outdated one.
        for token in observers.tokens { observers[token]?(self.isPaused) }
    }

    open func dispose() {
        guard !disposed else { return }
        disposed = true
        observers.removeAll()
        for continuation in continuations.values { continuation.finish() }
        continuations.removeAll()
    }
}
