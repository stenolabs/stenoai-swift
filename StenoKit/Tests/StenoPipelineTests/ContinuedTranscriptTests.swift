import Foundation
import StenoDomain
import StenoLibrary
import StenoTranscription
import Testing
@testable import StenoPipeline

@Suite("Continued transcript")
struct ContinuedTranscriptTests {
    @Test("the first recording stores its live text as it is")
    func firstRecording() async throws {
        try await withMeeting { library, meetingID in
            let live = revision("First", for: meetingID)

            try await ContinuedTranscript.store(live, in: library)
            // A retry must not add the text twice.
            try await ContinuedTranscript.store(live, in: library)

            #expect(try await library.loadCurrentRevision(meetingID: meetingID).id == live.id)
            #expect(try await texts(library, meetingID) == ["First"])
        }
    }

    @Test("live text of both tracks goes behind the transcript the meeting has")
    func continuedRecording() async throws {
        try await withMeeting { library, meetingID in
            let runID = RunID()
            let speaker = SpeakerReference.cluster(runID: runID, clusterID: "mic/SPEAKER_0")
            let first = revision("First", for: meetingID).turns[0]
            _ = try await library.appendRevision(TranscriptRevision(
                meetingID: meetingID,
                origin: .finalRun(runID),
                turns: [TranscriptTurn(
                    speaker: speaker, start: 0, end: 1, segments: first.segments
                )]
            ))

            try await ContinuedTranscript.store(TranscriptMapper.revision(
                from: [output("Mine", at: 10), output("Theirs", at: 11, channel: .system)],
                meetingID: meetingID,
                origin: .liveProvisional
            ), in: library)

            let current = try await library.loadCurrentRevision(meetingID: meetingID)
            #expect(current.origin == .liveProvisional)
            #expect(try await texts(library, meetingID) == ["First", "Mine", "Theirs"])
            #expect(current.turns.map(\.start) == [0, 10, 11])
            // Confirmed names hang on the run the earlier speakers come from.
            #expect(diarizationRunID(in: current) == runID)
        }
    }

    @Test("a corrected transcript stays a correction")
    func correctedTranscript() async throws {
        try await withMeeting { library, meetingID in
            let live = revision("Frist", for: meetingID)
            _ = try await library.appendRevision(live)
            let edited = revision("First", for: meetingID, origin: .userEdit(live.id))
            _ = try await library.appendRevision(edited)

            try await ContinuedTranscript.store(
                revision("Second", for: meetingID, at: 10), in: library
            )

            let current = try await library.loadCurrentRevision(meetingID: meetingID)
            #expect(current.origin == .userEdit(edited.id))
            #expect(try await texts(library, meetingID) == ["First", "Second"])
        }
    }

    @Test("a final run that already covers the added part is not extended")
    func finalRunCameFirst() async throws {
        try await withMeeting { library, meetingID in
            let complete = TranscriptMapper.revision(
                from: [output("First", at: 0), output("Second", at: 10)],
                meetingID: meetingID,
                origin: .finalRun(RunID())
            )
            _ = try await library.appendRevision(complete)

            try await ContinuedTranscript.store(
                revision("Second", for: meetingID, at: 10), in: library
            )

            #expect(try await library.loadCurrentRevision(meetingID: meetingID).id == complete.id)
        }
    }

    @Test("a transcript that cannot be read is not replaced")
    func unreadableTranscript() async throws {
        try await withMeeting { library, meetingID in
            let first = revision("First", for: meetingID)
            _ = try await library.appendRevision(first)
            let file = library.layout.revision(meetingID, revisionID: first.id)
            try Data("broken".utf8).write(to: file)
            let second = revision("Second", for: meetingID, at: 10)

            try await ContinuedTranscript.store(second, in: library)

            #expect(!FileManager.default.fileExists(
                atPath: library.layout.revision(meetingID, revisionID: second.id).path
            ))
        }
    }

    private func withMeeting(
        _ body: (Library, MeetingID) async throws -> Void
    ) async throws {
        try await withTemporaryDirectory { root in
            let library = try Library.open(at: root)
            let meeting = try await library.createMeeting(title: "Meeting", status: .ready)
            try await body(library, meeting.id)
        }
    }

    private func output(
        _ text: String,
        at start: TimeInterval,
        channel: TranscriptionChannel = .microphone
    ) -> TranscriptOutput {
        TranscriptOutput(localeIdentifier: "de-DE", blocks: [
            TranscriptionBlock(channel: channel, text: text, start: start, end: start + 1, words: []),
        ])
    }

    private func revision(
        _ text: String,
        for meetingID: MeetingID,
        at start: TimeInterval = 0,
        origin: TranscriptOrigin = .liveProvisional
    ) -> TranscriptRevision {
        TranscriptMapper.revision(from: output(text, at: start), meetingID: meetingID, origin: origin)
    }

    private func texts(_ library: Library, _ meetingID: MeetingID) async throws -> [String] {
        try await library.loadCurrentRevision(meetingID: meetingID)
            .turns.flatMap(\.segments).map(\.text)
    }
}
