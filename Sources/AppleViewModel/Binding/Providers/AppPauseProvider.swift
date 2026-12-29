#if os(watchOS)
import WatchKit
#elseif canImport(UIKit)
import UIKit
#endif

#if os(watchOS) || canImport(UIKit)

/// Pause provider driven by app visibility: it pauses when the app enters the
/// background and resumes when the app is about to be visible again.
///
/// An app that is only inactive is still visible, for example under a system alert,
/// and keeps updating. An app with several scenes pauses when the last one leaves
/// the foreground.
///
/// Mirrors the Dart `AppPauseProvider`.
@MainActor
public final class AppPauseProvider: BasePauseProvider {
    // Mutated on MainActor; deinit is the only nonisolated reader, once this
    // provider has no remaining owners. NotificationCenter removal is safe
    // from that final-release thread.
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    public override init() {
        super.init()
#if os(watchOS)
        observe(WKExtension.applicationDidEnterBackgroundNotification) { $0.pause() }
        observe(WKExtension.applicationWillEnterForegroundNotification) { $0.resume() }
#else
        observe(UIApplication.didEnterBackgroundNotification) { $0.pause() }
        observe(UIApplication.willEnterForegroundNotification) { $0.resume() }
#endif
    }

    /// Handles `name` before the poster continues: the system can suspend an app
    /// right after it enters the background, and a host has to refresh before it
    /// is shown again.
    private func observe(
        _ name: Notification.Name,
        _ handle: @escaping @MainActor @Sendable (AppPauseProvider) -> Void
    ) {
        observers.append(NotificationCenter.default.addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { handle(self) }
            }
        })
    }

    public override func dispose() {
        let center = NotificationCenter.default
        for observer in observers { center.removeObserver(observer) }
        observers.removeAll()
        super.dispose()
    }

    deinit {
        // A provider can be shared by several bindings. Their controllers only
        // cancel their own subscriptions; the provider releases its app-wide
        // observer tokens when its final owner goes away.
        let center = NotificationCenter.default
        for observer in observers { center.removeObserver(observer) }
    }
}
#endif
