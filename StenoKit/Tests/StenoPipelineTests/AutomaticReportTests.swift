import Foundation
import StenoDomain
import StenoIntelligence
import StenoLibrary
@testable import StenoPipeline
import Synchronization
import Testing

@Suite("Automatic reports")
struct AutomaticReportTests {
    @Test("a final transcript leads to one report on the on-device model")
    func createsReport() async throws {
        try await withTemporaryDirectory { root in
            let fixture = try await makePipelineFixture(at: root)
            let finished = Mutex<[JobID]>([])
            let coordinator = makeCoordinator(
                fixture,
                hooks: PipelineReportHooks(
                    automaticTemplateID: { _ in Template.standup.id },
                    didFinishReport: { job in finished.withLock { $0.append(job.id) } }
                )
            )
            await coordinator.start()
            try await coordinator.waitUntilIdle()
            await coordinator.stop()

            let jobs = try await reportJobs(fixture)
            let job = try #require(jobs.first)
            #expect(jobs.count == 1)
            #expect(job.status == .finished)
            #expect(job.templateID == Template.standup.id)
            #expect(job.textModelEndpointID == nil)
            #expect(job.textModelEndpointSnapshot == nil)
            #expect(finished.withLock { $0 } == [job.id])

            let reports = try TemplateResultStore(layout: fixture.library.layout)
                .list(meetingID: fixture.meeting.id)
            let current = try await fixture.library.loadCurrentRevision(
                meetingID: fixture.meeting.id
            )
            #expect(reports.count == 1)
            #expect(reports.first?.result.revisionID == current.id)
        }
    }

    @Test("a report does not depend on speaker separation")
    func diarizationFails() async throws {
        try await withTemporaryDirectory { root in
            let fixture = try await makePipelineFixture(at: root)
            let coordinator = makeCoordinator(
                fixture,
                diarization: .modelsMissing,
                hooks: automatic
            )
            await coordinator.start()
            try await coordinator.waitUntilIdle()
            await coordinator.stop()

            #expect(try await reportJobs(fixture).map(\.status) == [.finished])
        }
    }

    @Test("without a final transcript there is no report")
    func transcriptionFails() async throws {
        try await withTemporaryDirectory { root in
            let fixture = try await makePipelineFixture(at: root)
            let coordinator = makeCoordinator(fixture, transcription: .fail, hooks: automatic)
            await coordinator.start()
            try await coordinator.waitUntilIdle()
            await coordinator.stop()

            #expect(try await reportJobs(fixture).isEmpty)
        }
    }

    @Test("no report is created unless the app names a template")
    func disabled() async throws {
        try await withTemporaryDirectory { root in
            let fixture = try await makePipelineFixture(at: root)
            let coordinator = makeCoordinator(fixture, hooks: .disabled)
            await coordinator.start()
            try await coordinator.waitUntilIdle()
            await coordinator.stop()

            #expect(try await reportJobs(fixture).isEmpty)
        }
    }

    @Test("a meeting that is being continued waits for its last part")
    func waitsForLaterRun() async throws {
        try await withTemporaryDirectory { root in
            let fixture = try await makePipelineFixture(at: root)
            _ = try await fixture.library.updateMeetingStatus(
                fixture.meeting.id, to: .recording
            )
            let first = makeCoordinator(fixture, hooks: automatic)
            await first.start()
            try await first.waitUntilIdle()
            #expect(try await reportJobs(fixture).isEmpty)

            _ = try await fixture.library.updateMeetingStatus(
                fixture.meeting.id, to: .processing
            )
            try await fixture.jobStore.enqueue(
                Job(kind: .finalASR, meetingID: fixture.meeting.id)
            )
            try await first.waitUntilIdle()
            await first.stop()

            #expect(try await reportJobs(fixture).count == 1)
        }
    }

    private var automatic: PipelineReportHooks {
        PipelineReportHooks(automaticTemplateID: { _ in Template.meetingMinutes.id })
    }

    private func makeCoordinator(
        _ fixture: PipelineFixture,
        transcription: FakeTranscriptionProvider.Behavior = .succeed,
        diarization: FakeDiarizationProvider.Behavior = .succeed,
        hooks: PipelineReportHooks
    ) -> PipelineCoordinator {
        let provider = FakeTranscriptionProvider(behavior: transcription)
        return PipelineCoordinator(
            library: fixture.library,
            jobStore: fixture.jobStore,
            transcriptionProviderResolver: { _, _ in provider },
            diarizationProvider: FakeDiarizationProvider(behavior: diarization),
            textModelProviderResolver: { selection in
                guard selection == TextModelProviderSelection(endpointID: nil) else {
                    throw PipelineError.unknownTextModelEndpoint(selection.endpointID ?? "")
                }
                return ReportModel()
            },
            locale: Locale(identifier: "de-DE"),
            reportHooks: hooks
        )
    }

    private func reportJobs(_ fixture: PipelineFixture) async throws -> [Job] {
        try await fixture.jobStore.list().filter { $0.kind == .templateRender }
    }
}

private struct ReportModel: StructuredTextModelProvider {
    let descriptor = EngineDescriptor(name: "ReportModel", version: "1")
    let availability = TextModelAvailability.available
    let contextWindow = TextModelContextWindow(
        maximumTokens: 1_000_000,
        reservedResponseTokens: 0,
        safetyTokens: 0
    )

    func inputTokenCount(
        template: Template,
        request: TextModelRequest,
        context: RenderContext
    ) async throws -> Int {
        1
    }

    func generate(
        template: Template,
        request: TextModelRequest,
        context: RenderContext
    ) async throws -> StructuredTemplateOutput {
        StructuredTemplateOutput(sections: template.generatedSections.map {
            StructuredTemplateSection(sectionID: $0.id, markdown: "Text")
        })
    }
}
