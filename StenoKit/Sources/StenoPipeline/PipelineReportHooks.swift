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
    /// Adds the automatic report that goes with a final run.
    ///
    /// Decided once, when the run finishes: the queue takes reports last, so
    /// this one waits for speaker separation, also when that fails. Separating
    /// speakers again later adds nothing, and neither does turning automatic
    /// reports on after the run.
    ///
    /// The job carries no revision and no input fingerprint: names confirmed
    /// or text corrected while it waits belong in the report.
    static func enqueueIfDue(
        after finalRun: Job,
        library: Library,
        jobStore: JobStore,
        templateFor: (Meeting) -> String?,
        transaction: LibraryMutationTransaction
    ) throws {
        guard finalRun.kind == .finalASR else { return }
        let meeting = try library.loadMeeting(finalRun.meetingID, transaction: transaction)
        // A recording that is being continued gets another final run.
        guard meeting.status != .recording else { return }
        let templateID = templateFor(meeting)
        let jobs = try jobStore.list(transaction: transaction)
        let newID = reportID(for: finalRun)
        guard !jobs.contains(where: { $0.id == newID }) else { return }

        // An earlier run's report that still waits, or waits for another
        // attempt, would now describe this run's transcript. It goes even if
        // this run gets no report of its own.
        let earlierIDs = Set(jobs.filter {
            $0.kind == .finalASR && $0.meetingID == finalRun.meetingID
        }.map { reportID(for: $0) })
        let outdated = jobs.filter {
            earlierIDs.contains($0.id)
                && ($0.status == .queued
                    || $0.failureReason == .textModelLimitedInBackground)
        }
        guard templateID != nil || !outdated.isEmpty else { return }

        // A result that waits behind a correction, or was set aside because
        // tracks were added, is not what the user sees.
        let current = try library.loadCurrentRevision(
            meetingID: finalRun.meetingID,
            transaction: transaction
        )
        guard !current.turns.isEmpty,
              try MeetingDiarizationRequest.finalASRRunID(
                  of: current,
                  library: library,
                  transaction: transaction
              ) == StablePipelineIdentifiers.runID(for: finalRun)
        else { return }

        for job in outdated {
            _ = try jobStore.transition(job.id, to: .cancelled, transaction: transaction)
        }
        guard let templateID else { return }
        _ = try jobStore.ensureEnqueued(
            Job(
                id: newID,
                kind: .templateRender,
                meetingID: finalRun.meetingID,
                templateID: templateID,
                importGenerationID: finalRun.processingGenerationID
            ),
            transaction: transaction
        )
    }

    private static func reportID(for finalRun: Job) -> JobID {
        StablePipelineIdentifiers.downstreamJobID(after: finalRun.id, kind: .templateRender)
    }
}

/// Another attempt for reports the system refused to create in the background.
public enum LimitedReportRetrier {
    public static func requeue(jobStore: JobStore) async throws -> [JobID] {
        try await jobStore.requeueFailedJobs(
            kind: .templateRender,
            failureReason: .textModelLimitedInBackground,
            currentMeetingGenerationOnly: true
        )
    }
}
