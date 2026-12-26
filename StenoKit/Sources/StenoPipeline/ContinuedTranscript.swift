import Foundation
import StenoDomain
import StenoLibrary

/// The provisional transcript a meeting shows between the end of a recording
/// and its final run.
public enum ContinuedTranscript {
    /// Stores the live text of a recording behind the transcript the meeting
    /// already has, so neither is lost if the final run fails. Expects `live`
    /// in meeting time, see `AppendedTimeline`. Storing it again does nothing.
    ///
    /// A corrected transcript stays a correction. The final run then becomes a
    /// candidate the user decides on instead of replacing it.
    ///
    /// Reads and writes in one transaction: a correction or a final run that is
    /// saved at the same moment is extended and never overwritten.
    public static func store(
        _ live: TranscriptRevision,
        in library: Library
    ) async throws {
        let meetingID = live.meetingID
        try LibraryMutationCoordination.withExclusiveTransaction(
            layout: library.layout
        ) { transaction in
            // An earlier attempt may have written the revision without showing
            // it. Finish that first, or the check below would call it done.
            try library.recoverRevisionAppend(meetingID: meetingID, transaction: transaction)
            guard !FileManager.default.fileExists(
                atPath: library.layout.revision(meetingID, revisionID: live.id).path
            ) else { return }
            guard FileManager.default.fileExists(
                atPath: library.layout.currentRevision(meetingID).path
            ) else {
                _ = try library.appendRevision(live, transaction: transaction)
                return
            }
            // Replacing a transcript that cannot be read could bury a
            // correction. The final run still covers the new audio.
            guard let current = try? library.loadCurrentRevision(
                meetingID: meetingID,
                transaction: transaction
            ), !coversAllTracks(current, in: library, transaction: transaction) else { return }

            let origin: TranscriptOrigin = if case .userEdit = current.origin {
                .userEdit(current.id)
            } else {
                .liveProvisional
            }
            _ = try library.appendRevision(
                TranscriptRevision(
                    id: live.id,
                    meetingID: meetingID,
                    createdAt: live.createdAt,
                    origin: origin,
                    turns: current.turns + live.turns
                ),
                transaction: transaction
            )
        }
    }

    /// A final run queued earlier may start once the added tracks are stored
    /// and finish before the live text arrives. Goes by the tracks the run has
    /// read, since its text need not start where the live text does.
    private static func coversAllTracks(
        _ current: TranscriptRevision,
        in library: Library,
        transaction: LibraryMutationTransaction
    ) -> Bool {
        let meetingID = current.meetingID
        guard let runID = try? MeetingDiarizationRequest.finalASRRunID(
            of: current,
            library: library,
            transaction: transaction
        ),
            let data = try? Data(contentsOf: library.layout.runTranscript(meetingID, runID: runID)),
            let artifact = try? JSONDecoder().decode(FinalASRArtifact.self, from: data),
            let assets = try? library.listMediaAssets(
                meetingID: meetingID,
                transaction: transaction
            )
        else { return false }
        let covered = Set(artifact.tracks.map(\.assetID))
        return !assets.isEmpty && assets.allSatisfy { $0.duration <= 0 || covered.contains($0.id) }
    }
}
