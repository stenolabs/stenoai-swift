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
            ), !alreadyCovers(live, current) else { return }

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
    /// and finish before the live text arrives.
    private static func alreadyCovers(
        _ live: TranscriptRevision,
        _ current: TranscriptRevision
    ) -> Bool {
        guard case .finalRun = current.origin,
              let start = live.turns.map(\.start).min() else { return false }
        return current.turns.contains { turn in
            turn.segments.contains { $0.start >= start }
        }
    }
}
