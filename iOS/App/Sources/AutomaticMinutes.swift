import Foundation
import StenoDomain
import StenoIntelligence
import StenoPipeline
import SwiftUI
import UIKit
import UserNotifications

/// The user's choice to have minutes created after every final transcript.
///
/// Off by default, because it costs battery on every recording.
enum AutomaticMinutes {
    static let enabledKey = "steno.minutes.automatic"

    /// The template for automatic minutes, or nil when none are wanted or
    /// Apple Intelligence cannot create them. A run that is bound to fail
    /// would only leave an error the user never asked for.
    static func templateID(
        for meeting: Meeting,
        defaults: UserDefaults = .standard,
        availability: TextModelAvailability = FoundationModelsProvider().availability
    ) -> String? {
        guard defaults.bool(forKey: enabledKey), availability == .available else {
            return nil
        }
        return ReportTemplateChoice.defaultID(
            in: TemplateCatalogStore(defaults: defaults).load(),
            pinned: meeting.metadata?.pinnedTemplateID
        )
    }
}

/// Says that minutes are ready while Steno is not in front of the user.
///
/// Like `SystemRecordingStopNotifier` it names neither the meeting nor its
/// content, because the text appears on the lock screen.
@MainActor
enum MinutesReadyNotifier {
    nonisolated static let identifier = "steno.minutesReady"
    nonisolated static let title: LocalizedStringResource = "Minutes ready"
    nonisolated static let body: LocalizedStringResource = "Open Steno to read them."

    static func requestPermission() async {
        _ = try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert])
    }

    static func minutesReady() async {
        guard UIApplication.shared.applicationState == .background else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: title)
        content.body = String(localized: body)
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(
                identifier: identifier,
                content: content,
                trigger: nil
            )
        )
        // The user may have come back while the system took the request.
        if UIApplication.shared.applicationState != .background { withdraw() }
    }

    static func withdraw() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}

/// The templates offered on iPhone and iPad: the short summary, then the
/// catalog shared with the Mac, which knows nothing of the short summary.
enum ReportTemplateChoice {
    static func all(in catalog: TemplateCatalog) -> [Template] {
        [.basicSummary] + catalog.resolvedEntries().map(\.template)
            .filter { $0.id != Template.basicSummary.id }
    }

    /// The meeting's own template, then the default from the settings. The
    /// short summary is what applies while neither is set.
    static func defaultID(in catalog: TemplateCatalog, pinned: String? = nil) -> String {
        [pinned, catalog.defaultTemplateID]
            .compactMap { $0 }
            .first { $0 == Template.basicSummary.id || catalog.resolve(id: $0) != nil } ?? Template.basicSummary.id
    }

    /// Choosing the short summary clears the default. The catalog accepts only
    /// its own templates.
    static func setDefault(_ id: String, in store: TemplateCatalogStore = TemplateCatalogStore()) {
        var catalog = store.load()
        catalog.setDefault(id: id == Template.basicSummary.id ? nil : id)
        store.save(catalog)
    }
}

enum ReportTemplatePresentation {
    /// Built-in templates are named in the app's language. An edited copy or a
    /// template of the user's own keeps the name it was given.
    static func name(_ template: Template, locale: Locale = .autoupdatingCurrent) -> String {
        guard (Template.builtin(id: template.id) ?? .basicSummary).name == template.name,
              var resource = builtinName(template.id)
        else { return template.name }
        resource.locale = locale
        return String(localized: resource)
    }

    private static func builtinName(_ id: String) -> LocalizedStringResource? {
        switch id {
        case Template.basicSummary.id: "Short summary"
        case Template.meetingMinutes.id: "Full minutes"
        case Template.productDemo.id: "Product Demo"
        case Template.salesCall.id: "Sales Call"
        case Template.oneOnOne.id: "1:1"
        case Template.standup.id: "Standup"
        default: nil
        }
    }
}

struct MinutesSettingsSection: View {
    @AppStorage(AutomaticMinutes.enabledKey) private var isAutomatic = false
    @State private var catalog = TemplateCatalogStore().load()

    var body: some View {
        Section("Minutes") {
            Picker("Default template", selection: defaultTemplateID) {
                ForEach(ReportTemplateChoice.all(in: catalog), id: \.id) { template in
                    Text(verbatim: ReportTemplatePresentation.name(template))
                        .tag(template.id)
                }
            }
            Toggle("Create minutes automatically", isOn: $isAutomatic)
                .onChange(of: isAutomatic) { _, isOn in
                    guard isOn else { return }
                    Task { await MinutesReadyNotifier.requestPermission() }
                }
            Text("Steno creates them after the final transcript, only with Apple Intelligence on this device. Endpoints are never used automatically.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if isAutomatic, let message = MeetingReportsAvailabilityPresentation(
                FoundationModelsProvider().availability
            ).message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(Steno.Colors.uncertain)
            }
        }
        .onReceive(
            NotificationCenter.default
                .publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)
        ) { _ in
            let stored = TemplateCatalogStore().load()
            if stored != catalog { catalog = stored }
        }
    }

    private var defaultTemplateID: Binding<String> {
        Binding(
            get: { ReportTemplateChoice.defaultID(in: catalog) },
            set: { id in
                ReportTemplateChoice.setDefault(id)
                catalog = TemplateCatalogStore().load()
            }
        )
    }
}
