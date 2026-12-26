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

    @Test("an attempt cut off while writing is finished by the next one")
    func interruptedWrite() async throws {
        try await withMeeting { library, meetingID in
            let live = revision("First", for: meetingID)
            _ = try? await library.appendRevision(live, interruptAfterRevisionWrite: true)
            #expect(!FileManager.default.fileExists(
                atPath: library.layout.currentRevision(meetingID).path
            ))

            try await ContinuedTranscript.store(live, in: library)

            #expect(try await library.loadCurrentRevision(meetingID: meetingID).id == live.id)
        }
    }

    /// An earlier queued run may finish before the live text is stored. Its text
    /// may start a little before the live text does.
    @Test("only a final run over all tracks makes the live text needless", arguments: [false, true])
    func finalRunCameFirst(coversAllTracks: Bool) async throws {
        try await withMeeting { library, meetingID in
            var assets: [MediaAsset] = []
            for part in ["first", "second"] {
                let source = library.layout.meetingDirectory(meetingID)
                    .appendingPathComponent("\(part).caf")
                try Data(part.utf8).write(to: source)
                assets.append(try await library.registerMediaAsset(
                    for: meetingID,
                    sourceURL: source,
                    kind: .micTrack,
                    sampleRate: 48_000,
                    duration: 10
                ))
            }
            var outputs = [output("First", at: 0)]
            if coversAllTracks { outputs.append(output("Second", at: 9.5)) }
            let run = ProcessingRun(
                meetingID: meetingID,
                kind: .finalASR,
                engine: EngineDescriptor(name: "Test", version: "1"),
                status: .finished
            )
            let complete = TranscriptMapper.revision(
                from: outputs, meetingID: meetingID, origin: .finalRun(run.id)
            )
            let artifact = FinalASRArtifact(
                jobID: JobID(),
                revisionID: complete.id,
                tracks: zip(assets, outputs).map {
                    FinalASRTrackResult(assetID: $0.id, assetKind: $0.kind, output: $1)
                }
            )
            try FileManager.default.createDirectory(
                at: library.layout.runDirectory(meetingID, runID: run.id),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(run).write(
                to: library.layout.runMetadata(meetingID, runID: run.id)
            )
            try JSONEncoder().encode(artifact).write(
                to: library.layout.runTranscript(meetingID, runID: run.id)
            )
            _ = try await library.appendRevision(complete)

            try await ContinuedTranscript.store(
                revision("Second", for: meetingID, at: 10), in: library
            )

            let current = try await library.loadCurrentRevision(meetingID: meetingID)
            #expect((current.id == complete.id) == coversAllTracks)
            #expect(try await texts(library, meetingID) == ["First", "Second"])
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
