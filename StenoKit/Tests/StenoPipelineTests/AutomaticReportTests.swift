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

    @Test("stopping during speaker separation still leads to one report with speakers")
    func stopsAndResumes() async throws {
        try await withTemporaryDirectory { root in
            let fixture = try await makePipelineFixture(at: root)
            let stopped = makeCoordinator(fixture, diarization: .block, hooks: automatic)
            await stopped.start()
            try await eventually {
                try await fixture.jobStore.list().contains {
                    $0.kind == .diarization && $0.status == .running
                }
            }
            await stopped.stop()
            #expect(try await reportJobs(fixture).map(\.status) == [.queued])

            let resumed = makeCoordinator(fixture, hooks: automatic)
            await resumed.start()
            try await resumed.waitUntilIdle()
            await resumed.stop()

            let current = try await fixture.library.loadCurrentRevision(
                meetingID: fixture.meeting.id
            )
            let reports = try TemplateResultStore(layout: fixture.library.layout)
                .list(meetingID: fixture.meeting.id)
            #expect(reports.map(\.result.revisionID) == [current.id])
            #expect(current.turns.contains {
                if case .cluster = $0.speaker { return true }
                return false
            })
        }
    }

    @Test("a result that waits behind a correction gets no report")
    func correctionStaysVisible() async throws {
        try await withTemporaryDirectory { root in
            let fixture = try await makePipelineFixture(at: root)
            let live = TranscriptRevision(
                meetingID: fixture.meeting.id,
                origin: .liveProvisional,
                turns: [TranscriptTurn(
                    speaker: .channel("microphone"),
                    start: 0,
                    end: 1,
                    segments: [TranscriptSegment(text: "Live", start: 0, end: 1, words: [])]
                )]
            )
            _ = try await fixture.library.appendRevision(live)
            _ = try await fixture.library.appendRevision(TranscriptRevision(
                meetingID: fixture.meeting.id, origin: .userEdit(live.id), turns: live.turns
            ))
            let coordinator = makeCoordinator(fixture, hooks: automatic)
            await coordinator.start()
            try await coordinator.waitUntilIdle()
            await coordinator.stop()

            #expect(try await reportJobs(fixture).isEmpty)
        }
    }

    @Test("a later final run replaces the waiting report of an earlier one")
    func laterRunReplacesWaitingReport() async throws {
        try await withTemporaryDirectory { root in
            let fixture = try await makePipelineFixture(at: root)
            try await fixture.jobStore.enqueue(
                Job(kind: .finalASR, meetingID: fixture.meeting.id)
            )
            let coordinator = makeCoordinator(fixture, hooks: automatic)
            await coordinator.start()
            try await coordinator.waitUntilIdle()
            await coordinator.stop()

            let statuses = try await reportJobs(fixture).map(\.status)
            #expect(statuses.filter { $0 == .finished }.count == 1)
            #expect(statuses.filter { $0 == .cancelled }.count == 1)
        }
    }

    @Test("a later final run also replaces a report refused in the background")
    func laterRunReplacesRefusedReport() async throws {
        try await withTemporaryDirectory { root in
            let fixture = try await makePipelineFixture(at: root)
            let limited = makeCoordinator(
                fixture,
                hooks: automatic,
                model: ReportModel(error: .limitedInBackground)
            )
            await limited.start()
            try await limited.waitUntilIdle()
            await limited.stop()

            try await fixture.jobStore.enqueue(
                Job(kind: .finalASR, meetingID: fixture.meeting.id)
            )
            let resumed = makeCoordinator(fixture, hooks: automatic)
            await resumed.start()
            try await resumed.waitUntilIdle()
            await resumed.stop()

            #expect(try await LimitedReportRetrier.requeue(jobStore: fixture.jobStore).isEmpty)
            #expect(
                try await reportJobs(fixture).filter { $0.status == .finished }.count == 1
            )
        }
    }

    @Test("a later final run withdraws an outdated report even without one of its own")
    func laterRunWithoutReportWithdrawsRefusedReport() async throws {
        try await withTemporaryDirectory { root in
            let fixture = try await makePipelineFixture(at: root)
            let limited = makeCoordinator(
                fixture,
                hooks: automatic,
                model: ReportModel(error: .limitedInBackground)
            )
            await limited.start()
            try await limited.waitUntilIdle()
            await limited.stop()
            #expect(try await reportJobs(fixture).map(\.status) == [.failed])

            try await fixture.jobStore.enqueue(
                Job(kind: .finalASR, meetingID: fixture.meeting.id)
            )
            let resumed = makeCoordinator(fixture, hooks: .disabled)
            await resumed.start()
            try await resumed.waitUntilIdle()
            await resumed.stop()

            #expect(try await reportJobs(fixture).map(\.status) == [.cancelled])
        }
    }

    @Test("minutes refused in the background are tried again on request")
    func retriesLimitedReport() async throws {
        try await withTemporaryDirectory { root in
            let fixture = try await makePipelineFixture(at: root)
            let limited = makeCoordinator(
                fixture,
                hooks: automatic,
                model: ReportModel(error: .limitedInBackground)
            )
            await limited.start()
            try await limited.waitUntilIdle()
            await limited.stop()
            let failed = try #require(try await reportJobs(fixture).first)
            #expect(failed.status == .failed)
            #expect(failed.failureReason == .textModelLimitedInBackground)

            #expect(
                try await LimitedReportRetrier.requeue(jobStore: fixture.jobStore) == [failed.id]
            )
            let resumed = makeCoordinator(fixture, hooks: automatic)
            await resumed.start()
            try await resumed.waitUntilIdle()
            await resumed.stop()
            #expect(try await reportJobs(fixture).map(\.status) == [.finished])
        }
    }

    private var automatic: PipelineReportHooks {
        PipelineReportHooks(automaticTemplateID: { _ in Template.meetingMinutes.id })
    }

    private func makeCoordinator(
        _ fixture: PipelineFixture,
        transcription: FakeTranscriptionProvider.Behavior = .succeed,
        diarization: FakeDiarizationProvider.Behavior = .succeed,
        hooks: PipelineReportHooks,
        model: ReportModel = ReportModel()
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
                return model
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
    var error: TextModelProviderError?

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
        if let error { throw error }
        return StructuredTemplateOutput(sections: template.generatedSections.map {
            StructuredTemplateSection(sectionID: $0.id, markdown: "Text")
        })
    }
}
