import Foundation
import StenoAudioCore
import StenoDomain
import StenoLibrary
import StenoPipeline
import StenoTranscription
import StenoiOSAudio

/// What a recording needs to pick up again in the same meeting after the
/// system took the microphone away.
///
/// The language and the transcription plan are the ones the interrupted run
/// used. A changed setting must not split one meeting across two engines.
struct RecordingContinuation: Equatable, Sendable {
    let meetingID: MeetingID
    let locale: Locale
    let languageWasChosenExplicitly: Bool
    let plan: TranscriptionPlan
}

/// A microphone the recording model can ask whether it is still running.
protocol RecordingMicrophone: AudioSource {
    var running: Bool { get async }
}

extension MicrophoneCapture: RecordingMicrophone {}

/// Everything the recording model takes from the device.
///
/// A seam so the interruption path can be tested without an audio session.
struct RecordingCaptureEnvironment: Sendable {
    typealias EndSession = @Sendable () async -> Void

    let sessionEvents: @Sendable () async -> AsyncStream<AudioSessionEvent>
    /// Claims the shared audio session and returns how to give it back.
    let beginSession: @Sendable () async throws -> EndSession
    let makeMicrophone: @Sendable () -> any RecordingMicrophone
    let makeActivityManager: @Sendable () -> any RecordingActivityManaging
    let availableDiskBytes: @Sendable (URL) throws -> Int64

    static func live(_ session: AudioSessionController) -> RecordingCaptureEnvironment {
        RecordingCaptureEnvironment(
            sessionEvents: { await session.events() },
            beginSession: {
                let lease = try await session.beginRecording()
                return { try? await session.endRecording(lease) }
            },
            makeMicrophone: { MicrophoneCapture() },
            makeActivityManager: { ScreenAwakeManager() },
            availableDiskBytes: { try DiskSpaceChecker().availableBytes(at: $0) }
        )
    }
}

/// Stops the processing chain of one meeting while it is recorded into again.
///
/// The chain writes the meeting status. Left running, it would mark a meeting
/// as ready while its microphone is open, and the launch recovery only looks
/// at meetings marked as recording: a crash would then strand the new audio.
/// The work is not lost, because the next stop schedules a final run over all
/// tracks.
enum MeetingProcessingPause {
    private static let chainedKinds: Set<Job.Kind> = [
        .finalASR, .diarization, .identitySuggestion,
    ]

    static func cancelProcessing(
        of meetingID: MeetingID,
        jobStore: JobStore,
        coordinator: PipelineCoordinator,
        attempts: Int = 600,
        retryInterval: Duration = .milliseconds(50)
    ) async {
        for _ in 0..<attempts {
            guard let jobs = try? await jobStore.list() else { return }
            let active = jobs.filter {
                $0.meetingID == meetingID
                    && chainedKinds.contains($0.kind)
                    && ($0.status == .queued || $0.status == .running)
            }
            guard !active.isEmpty else { return }
            for job in active {
                // A job that is already committing finishes and queues its
                // successor, which the next pass cancels.
                try? await coordinator.cancel(jobID: job.id)
            }
            try? await Task.sleep(for: retryInterval)
        }
    }
}
