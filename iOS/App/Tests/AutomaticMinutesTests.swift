import Foundation
import StenoDomain
import StenoIntelligence
import Testing
@testable import Steno

@MainActor
@Suite("Automatic minutes")
struct AutomaticMinutesTests {
    @Test("nothing is created until the user asks for it")
    func offByDefault() throws {
        try withDefaults { defaults in
            #expect(templateID(defaults) == nil)
        }
    }

    @Test("the default template is used unless the meeting has its own")
    func picksTemplate() throws {
        try withDefaults { defaults in
            defaults.set(true, forKey: AutomaticMinutes.enabledKey)
            #expect(templateID(defaults) == Template.basicSummary.id)

            let store = TemplateCatalogStore(defaults: defaults)
            ReportTemplateChoice.setDefault(Template.standup.id, in: store)
            #expect(templateID(defaults) == Template.standup.id)
            #expect(
                templateID(defaults, pinned: Template.salesCall.id) == Template.salesCall.id
            )
            #expect(templateID(defaults, pinned: "deleted") == Template.standup.id)

            ReportTemplateChoice.setDefault(Template.basicSummary.id, in: store)
            #expect(templateID(defaults) == Template.basicSummary.id)
        }
    }

    @Test("the short summary, the full minutes and own templates are all offered once")
    func offersEveryTemplate() {
        let custom = CustomTemplate(id: "own", name: "Own", description: "", body: "Write.")
        let offered = ReportTemplateChoice.all(in: TemplateCatalog(customTemplates: [custom]))
            .map(\.id)

        #expect(offered == [Template.basicSummary.id]
            + Template.builtinTemplates.map(\.id) + ["own"])
    }

    @Test("without Apple Intelligence no run is started that is bound to fail")
    func needsOnDeviceModel() throws {
        try withDefaults { defaults in
            defaults.set(true, forKey: AutomaticMinutes.enabledKey)
            #expect(AutomaticMinutes.templateID(
                for: meeting(),
                defaults: defaults,
                availability: .unavailable(.modelNotReady)
            ) == nil)
        }
    }

    @Test("an edited built-in template keeps the user's name")
    func templateNames() {
        let german = Locale(identifier: "de")
        let edited = Template(
            id: Template.standup.id,
            name: "Daily",
            description: Template.standup.description,
            sections: Template.standup.sections,
            prompts: Template.standup.prompts
        )

        #expect(
            ReportTemplatePresentation.name(.meetingMinutes, locale: german)
                == "Vollständiges Protokoll"
        )
        #expect(ReportTemplatePresentation.name(.basicSummary, locale: german) == "Kurzfassung")
        #expect(ReportTemplatePresentation.name(edited, locale: german) == "Daily")
    }

    private func templateID(_ defaults: UserDefaults, pinned: String? = nil) -> String? {
        AutomaticMinutes.templateID(
            for: meeting(pinned: pinned),
            defaults: defaults,
            availability: .available
        )
    }

    private func meeting(pinned: String? = nil) -> Meeting {
        Meeting(
            title: "Weekly",
            status: .ready,
            metadata: MeetingMetadata(pinnedTemplateID: pinned)
        )
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "AutomaticMinutesTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }
}
