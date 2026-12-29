import Foundation

/// Collects cleanup blocks and runs them in registration order during `dispose()`.
///
/// Corresponds to the Dart `AutoDisposeController`.
@MainActor
public final class AutoDisposeController {
    private var blocks: [() -> Void] = []

    public init() {
        // A builder can fail before anything owns this controller. Keep it alive
        // until that builder either commits or rolls back.
        ConstructionTransaction.active?.register { self.dispose() }
    }

    /// For a ViewModel, which registers its cleanup with its own builder only.
    init(ownedByViewModel: Void) {}

    public func addDispose(_ block: @escaping () -> Void) {
        blocks.append(block)
    }

    /// Runs what has been registered since the last call.
    public func dispose() {
        // A failed builder can roll back after the ViewModel has been disposed.
        // Clear first, so that repeated or reentrant disposal is harmless.
        let registered = blocks
        blocks.removeAll()
        for block in registered { block() }
    }
}
