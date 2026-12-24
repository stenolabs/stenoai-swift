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

        let requiresConfirmation = recordedDuration.map(
            ShortRecordingDecision.requiresConfirmation
        ) == true
        let earlier = await Self.earlierTranscript(of: meetingID, in: library)
        // The check above suspends. A duplicate call may have got here first.
        if completed.contains(meetingID) { return }
        if let inFlight = inFlight[meetingID] {
            try await inFlight.value
            return
        }

        let work = prepared[meetingID] ?? Self.prepare(
            meeting: meeting,
            output: requiresConfirmation ? nil : output,
            earlier: earlier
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

    private enum EarlierTranscript {
        case absent
        case revision(TranscriptRevision)
        case unreadable
    }

    private static func earlierTranscript(
        of meetingID: MeetingID,
        in library: Library
    ) async -> EarlierTranscript {
        guard FileManager.default.fileExists(
            atPath: library.layout.currentRevision(meetingID).path
        ) else { return .absent }
        guard let revision = try? await library.loadCurrentRevision(meetingID: meetingID) else {
            return .unreadable
        }
        return .revision(revision)
    }

    private static func prepare(
        meeting: Meeting,
        output: TranscriptOutput?,
        earlier: EarlierTranscript
    ) -> Prepared {
        var revision: TranscriptRevision?
        if let output, !output.blocks.isEmpty {
            let live = TranscriptMapper.revision(
                from: output,
                meetingID: meeting.id,
                origin: .liveProvisional
            )
            switch earlier {
            case .absent:
                revision = live
            case .revision(let current):
                revision = continued(current, with: live)
            case .unreadable:
                // Replacing a transcript that cannot be read could bury a
                // correction. The final run still covers the new audio.
                revision = nil
            }
        }
        return Prepared(
            revision: revision,
            job: Job.finalASR(for: meeting)
        )
    }

    /// Puts the live text of a continued recording behind the transcript the
    /// meeting already has, so neither is lost if the final run fails.
    ///
    /// A corrected transcript stays a correction. The final run then becomes a
    /// candidate the user decides on instead of replacing it.
    private static func continued(
        _ current: TranscriptRevision,
        with live: TranscriptRevision
    ) -> TranscriptRevision {
        let origin: TranscriptOrigin = if case .userEdit = current.origin {
            .userEdit(current.id)
        } else {
            .liveProvisional
        }
        return TranscriptRevision(
            id: live.id,
            meetingID: live.meetingID,
            createdAt: live.createdAt,
            origin: origin,
            turns: current.turns + live.turns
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
