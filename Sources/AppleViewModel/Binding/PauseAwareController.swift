import Foundation

/// Aggregates multiple `ViewModelBindingPauseProvider` sources into a single
/// pause/resume signal. If **any** provider reports paused, the controller is
/// paused; only when **all** providers report resumed does it resume.
///
/// Equivalent to the Dart `PauseAwareController`.
@MainActor
public final class PauseAwareController {
    private let onPause: () -> Void
    private let onResume: () -> Void

    private var providers: [ProviderSlot] = []
    private var providerStates: [ObjectIdentifier: Bool] = [:]
    private(set) public var isPaused: Bool = false
    private var disposed = false

    public init(
        onPause: @escaping () -> Void,
        onResume: @escaping () -> Void
    ) {
        self.onPause = onPause
        self.onResume = onResume
    }

    public func addProvider(_ provider: any ViewModelBindingPauseProvider) {
        if disposed { return }
        let slot = ProviderSlot(provider: provider)
        if providers.contains(where: { $0.id == slot.id }) { return }
        providers.append(slot)
        subscribe(slot)
    }

    public func removeProvider(_ provider: any ViewModelBindingPauseProvider) {
        if disposed { return }
        let id = ObjectIdentifier(provider)
        providers.removeAll { slot in
            guard slot.id == id else { return false }
            slot.cancel?()
            return true
        }
        providerStates.removeValue(forKey: id)
        reevaluate()
    }

    public func dispose() {
        guard !disposed else { return }
        disposed = true
        for slot in providers { slot.cancel?() }
        providers.removeAll()
        providerStates.removeAll()
    }

    // MARK: - Internals

    private func subscribe(_ slot: ProviderSlot) {
        let id = slot.id
        if let provider = slot.provider as? BasePauseProvider {
            slot.cancel = provider.observe { [weak self] shouldPause in
                self?.providerStates[id] = shouldPause
                self?.reevaluate()
            }
            return
        }
        let stream = slot.provider.pauseStateChanges
        let task = Task { @MainActor [weak self, weak slot] in
            for await shouldPause in stream {
                // Cancellation cannot retract an element whose next() has
                // already resumed. Check the exact subscription, not just the
                // provider id: removing and re-adding a shared provider creates
                // a new slot that must ignore events from its previous task.
                guard let self, !self.disposed,
                      let slot, !Task.isCancelled,
                      self.providers.contains(where: { $0 === slot }) else { return }
                self.providerStates[id] = shouldPause
                self.reevaluate()
            }
        }
        slot.cancel = { task.cancel() }
    }

    private func reevaluate() {
        if disposed { return }
        let anyPaused = providerStates.values.contains(true)
        guard anyPaused != isPaused else { return }
        isPaused = anyPaused
        if isPaused {
            onPause()
        } else {
            onResume()
        }
    }

    /// Holds a provider together with the cancellation of its subscription, for
    /// `removeProvider` and `dispose`.
    private final class ProviderSlot {
        let id: ObjectIdentifier
        let provider: any ViewModelBindingPauseProvider
        var cancel: (() -> Void)?

        init(provider: any ViewModelBindingPauseProvider) {
            self.id = ObjectIdentifier(provider)
            self.provider = provider
        }
    }
}
