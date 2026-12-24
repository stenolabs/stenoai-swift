import Foundation
import UIKit
import UserNotifications

/// Tells the user that a recording ended without them, while Steno is not in
/// front of them.
@MainActor
protocol RecordingStopNotifying: AnyObject, Sendable {
    /// Asks for permission. Called once capture runs, so the system prompt can
    /// never delay or replace a recording.
    func requestPermission() async
    func recordingStoppedUnexpectedly() async
    /// Withdraws a notification that no longer describes the situation.
    func withdraw()
}

/// The text names neither the meeting nor its content, because it appears on
/// the lock screen. There is no sound: the phone lies on a meeting table.
@MainActor
final class SystemRecordingStopNotifier: RecordingStopNotifying {
    static let identifier = "steno.recordingStopped"
    static let title: LocalizedStringResource = "Recording stopped"
    static let body: LocalizedStringResource =
        "Steno is no longer recording. Open the app to see why."

    func requestPermission() async {
        _ = try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert])
    }

    func recordingStoppedUnexpectedly() async {
        // In the foreground the app itself says so.
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: Self.title)
        content.body = String(localized: Self.body)
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(
                identifier: Self.identifier,
                content: content,
                trigger: nil
            )
        )
        // The user may have come back while the system took the request.
        if UIApplication.shared.applicationState == .active { withdraw() }
    }

    func withdraw() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.identifier])
        center.removeDeliveredNotifications(withIdentifiers: [Self.identifier])
    }
}

/// Holds background time while an interrupted recording is being saved.
///
/// Losing the audio session also ends what keeps the app running behind a
/// locked screen, and the original still has to be closed and registered.
@MainActor
final class RecordingSaveBackgroundTime {
    private let provider: any BackgroundActivityProviding
    private var token: BackgroundActivityToken?

    init(provider: any BackgroundActivityProviding) {
        self.provider = provider
    }

    func begin() {
        guard token == nil else { return }
        token = provider.begin { [weak self] in self?.end() }
    }

    func end() {
        guard let token else { return }
        self.token = nil
        provider.end(token)
    }
}
