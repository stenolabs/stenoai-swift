import Foundation
import StenoDomain
import StenoLibrary

/// What an app adds to the pipeline's handling of reports.
public struct PipelineReportHooks: Sendable {
    /// Neither creates reports nor announces them.
    public static let disabled = PipelineReportHooks()

    /// Names the template for a report the pipeline creates by itself once a
    /// meeting's final transcript has been processed, or nil for none.
    ///
    /// Such a report always uses the on-device model. Nobody is there to
    /// agree to sending the transcript to an external endpoint.
    public var automaticTemplateID: @Sendable (Meeting) -> String?
    /// Called after a report has been saved, whoever asked for it.
    public var didFinishReport: @Sendable (Job) async -> Void

    public init(
        automaticTemplateID: @escaping @Sendable (Meeting) -> String? = { _ in nil },
        didFinishReport: @escaping @Sendable (Job) async -> Void = { _ in }
    ) {
        self.automaticTemplateID = automaticTemplateID
        self.didFinishReport = didFinishReport
    }
}

enum AutomaticReport {
    /// Adds the automatic report when `job` is the last step after a final
    /// transcript. Speaker separation is optional, so its failure also counts
    /// as the last step.
    ///
    /// The job carries no revision and no input fingerprint: names confirmed
    /// or text corrected while it waits belong in the report. Its identity
    /// comes from the final run, so each run leads to one report at most, and
    /// separating speakers again later does not add another.
    static func enqueueIfDue(
        after job: Job,
        library: Library,
        jobStore: JobStore,
        templateFor: (Meeting) -> String?,
        transaction: LibraryMutationTransaction
    ) throws {
        guard job.kind == .diarization || job.kind == .identitySuggestion else { return }
        let jobs = try jobStore.list(transaction: transaction)
        let meeting = try library.loadMeeting(job.meetingID, transaction: transaction)
        // While more is being recorded or processed, a later run follows.
        guard meeting.status != .recording,
              PipelineCompletionPolicy.shouldMarkMeetingReady(after: job, jobs: jobs),
              let finalRun = jobs.first(where: {
                  $0.kind == .finalASR
                      && $0.status == .finished
                      && $0.meetingID == job.meetingID
                      && $0.processingGenerationID == job.processingGenerationID
                      && isStep(job, after: $0)
              })
        else { return }
        let reportID = StablePipelineIdentifiers.downstreamJobID(
            after: finalRun.id,
            kind: .templateRender
        )
        guard !jobs.contains(where: { $0.id == reportID }),
              try !library.loadCurrentRevision(
                  meetingID: job.meetingID,
                  transaction: transaction
              ).turns.isEmpty,
              let templateID = templateFor(meeting)
        else { return }
        _ = try jobStore.ensureEnqueued(
            Job(
                id: reportID,
                kind: .templateRender,
                meetingID: job.meetingID,
                templateID: templateID,
                importGenerationID: job.processingGenerationID
            ),
            transaction: transaction
        )
    }

    private static func isStep(_ job: Job, after finalRun: Job) -> Bool {
        let diarizationID = StablePipelineIdentifiers.downstreamJobID(
            after: finalRun.id,
            kind: .diarization
        )
        return job.id == diarizationID
            || job.id == StablePipelineIdentifiers.downstreamJobID(
                after: diarizationID,
                kind: .identitySuggestion
            )
    }
}
