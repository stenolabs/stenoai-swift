import Foundation
import StenoDomain
import StenoLibrary
import StenoTranscription

actor RecordingFinalizer {
    private struct Prepared: Sendable {
        let revision: TranscriptRevision?
        let job: Job
    }

    private var prepared: [MeetingID: Prepared] = [:]
    private var inFlight: [MeetingID: Task<Void, Error>] = [:]
    private var completed: Set<MeetingID> = []

    /// Lets a meeting be finalized once more, because audio is being added to
    /// it. Without this the second stop would count as a duplicate of the first
    /// and the added audio would never be transcribed.
    func reopen(_ meetingID: MeetingID) {
        completed.remove(meetingID)
        prepared[meetingID] = nil
    }

    func finalize(
        meeting: Meeting,
        output: TranscriptOutput?,
        recordedDuration: TimeInterval? = nil,
        library: Library,
        jobStore: JobStore
    ) async throws {
        let meetingID = meeting.id
        if completed.contains(meetingID) {
            return
        }
        if let inFlight = inFlight[meetingID] {
            try await inFlight.value
            return
        }

        let liveOutput = await Self.hasBetterTranscript(meetingID, in: library) ? nil : output
        // The check above suspends. A duplicate call may have got here first.
        if completed.contains(meetingID) { return }
        if let inFlight = inFlight[meetingID] {
            try await inFlight.value
            return
        }

        let work = prepared[meetingID] ?? Self.prepare(
            meeting: meeting,
            output: recordedDuration.map(ShortRecordingDecision.requiresConfirmation) == true ? nil : liveOutput
        )
        prepared[meetingID] = work

        let task = Task {
            if let revision = work.revision {
                try await Self.persist(revision, in: library)
            }
            let decisions = ShortRecordingDecisionStore(layout: library.layout)
            if let recordedDuration, ShortRecordingDecision.requiresConfirmation(duration: recordedDuration) {
                try decisions.save(ShortRecordingDecision(
                    job: work.job, duration: recordedDuration, continuesExistingMeeting: false
                ))
            } else {
                try await Self.persist(work.job, in: jobStore)
                try decisions.remove(meetingID)
            }
        }
        inFlight[meetingID] = task

        do {
            try await task.value
            completed.insert(meetingID)
            prepared[meetingID] = nil
            inFlight[meetingID] = nil
        } catch {
            inFlight[meetingID] = nil
            throw error
        }
    }

    /// Live text is a stopgap. In a continued meeting it must not replace a
    /// final or corrected transcript while the next final run is pending.
    private static func hasBetterTranscript(
        _ meetingID: MeetingID,
        in library: Library
    ) async -> Bool {
        guard let current = try? await library.loadCurrentRevision(meetingID: meetingID) else {
            return false
        }
        return current.origin != .liveProvisional
    }

    private static func prepare(
        meeting: Meeting,
        output: TranscriptOutput?
    ) -> Prepared {
        let revision: TranscriptRevision?
        if let output, !output.blocks.isEmpty {
            revision = TranscriptMapper.revision(
                from: output,
                meetingID: meeting.id,
                origin: .liveProvisional
            )
        } else {
            revision = nil
        }
        return Prepared(
            revision: revision,
            job: Job.finalASR(for: meeting)
        )
    }

    private static func persist(
        _ revision: TranscriptRevision,
        in library: Library
    ) async throws {
        let url = library.layout.revision(
            revision.meetingID,
            revisionID: revision.id
        )
        if FileManager.default.fileExists(atPath: url.path) {
            let existing = try await library.loadRevision(
                revision.id,
                meetingID: revision.meetingID
            )
            guard existing == revision else {
                throw RecordingFinalizerError.conflictingArtifact(url)
            }
            return
        }
        _ = try await library.appendRevision(revision)
    }

    private static func persist(_ job: Job, in jobStore: JobStore) async throws {
        let url = jobStore.layout.job(job.id)
        if FileManager.default.fileExists(atPath: url.path) {
            let existing = try await jobStore.load(job.id)
            guard existing.id == job.id,
                  existing.kind == job.kind,
                  existing.meetingID == job.meetingID
            else {
                throw RecordingFinalizerError.conflictingArtifact(url)
            }
            return
        }
        try await jobStore.enqueue(job)
    }
}

private enum RecordingFinalizerError: LocalizedError {
    case conflictingArtifact(URL)

    var errorDescription: String? {
        switch self {
        case .conflictingArtifact(let url):
            "A different recording result already exists at \(url.lastPathComponent)."
        }
    }
}
