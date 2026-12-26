import AVFAudio
import Foundation
import StenoAudioCore
import StenoDomain
import StenoLibrary
import StenoPipeline
import StenoTranscription
import StenoiOSAudio
import Testing
@testable import Steno

@Suite("Interrupted recordings")
@MainActor
struct RecordingContinuationTests {
    @Test("a call saves the audio, notifies once and offers to continue")
    func interruptionSavesAndOffersContinuation() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }

        try await fixture.startAndInterrupt()

        let continuation = try #require(fixture.model.continuation)
        #expect(continuation.meetingID == fixture.model.meetingID)
        #expect(continuation.locale.identifier == "de-DE")
        #expect(continuation.languageWasChosenExplicitly)
        #expect(fixture.notifier.stopCount == 1)
        #expect(fixture.background.beginCount == 1)
        #expect(fixture.background.openTokens.isEmpty)
        #expect(fixture.device.openSessions == 0)
        #expect(try await fixture.library.listMediaAssets(
            meetingID: continuation.meetingID
        ).count == 1)
    }

    @Test("stopping by hand neither notifies nor offers to continue")
    func deliberateStopStaysSilent() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }

        await fixture.start()
        await fixture.device.emit()
        await fixture.model.stop()

        #expect(fixture.model.state == .idle)
        #expect(fixture.model.continuation == nil)
        #expect(fixture.notifier.stopCount == 0)
        #expect(fixture.background.beginCount == 0)
    }

    @Test("continuing appends a second original to the same meeting")
    func continuingAppendsToTheSameMeeting() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.startAndInterrupt()
        let meetingID = try #require(fixture.model.continuation?.meetingID)
        let first = try #require(
            try await fixture.library.listMediaAssets(meetingID: meetingID).first
        )
        #expect(try await fixture.jobStore.list().count == 1)

        await fixture.model.continueInterruptedRecording()

        #expect(fixture.model.state == .recording)
        #expect(fixture.model.continuation == nil)
        #expect(fixture.model.meetingID == meetingID)
        #expect(fixture.model.elapsed >= first.duration)
        #expect(try await fixture.library.loadMeeting(meetingID).status == .recording)

        await fixture.device.emit()
        await fixture.model.stop()

        let assets = try await fixture.library.listMediaAssets(meetingID: meetingID)
        #expect(fixture.model.state == .idle)
        #expect(assets.count == 2)
        #expect(assets.contains { $0.id == first.id && $0.fileName == first.fileName })
        #expect(AppendedTimeline.timelineEnd(of: assets) > first.duration)
        #expect(try await fixture.library.listMeetings().count == 1)
        #expect(try await fixture.library.loadMeeting(meetingID).status == .ready)
        // Both halves are far below the limit for short recordings. They are
        // processed anyway: the first was cut off, the second was asked for.
        #expect(try await fixture.jobStore.list().count == 2)
        #expect(try ShortRecordingDecisionStore(layout: fixture.library.layout)
            .load(meetingID) == nil)
    }

    /// Once before the capture is prepared, once after the recovery marker is set.
    @Test(
        "a failed attempt keeps the offer and leaves the processing alone",
        arguments: [false, true]
    )
    func failedContinuationChangesNothing(diskIsFull: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.startAndInterrupt()
        let continuation = try #require(fixture.model.continuation)
        let jobs = try await fixture.jobStore.list()
        if diskIsFull {
            fixture.device.disk.fill()
        } else {
            fixture.device.refusesSession = true
        }

        await fixture.model.continueInterruptedRecording()

        guard case .failed = fixture.model.state else {
            Issue.record("Expected a failure, got \(fixture.model.state)")
            return
        }
        #expect(fixture.model.continuation == continuation)
        #expect(try await fixture.jobStore.list() == jobs)
        #expect(try await fixture.library.loadMeeting(continuation.meetingID).status == .ready)
        // No marker either: the next launch has nothing to make up for.
        #expect(try CaptureRecovery.requireFinalization(
            layout: fixture.library.layout,
            meetingID: continuation.meetingID
        ))
        try CaptureRecovery.completeFinalization(
            layout: fixture.library.layout,
            meetingID: continuation.meetingID
        )

        fixture.device.refusesSession = false
        fixture.device.disk.free()
        await fixture.model.continueInterruptedRecording()
        #expect(fixture.model.state == .recording)
        await fixture.model.stop()
    }

    @Test("a new recording replaces the offer")
    func newRecordingReplacesTheOffer() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.startAndInterrupt()
        let interrupted = try #require(fixture.model.continuation?.meetingID)

        await fixture.start()

        #expect(fixture.model.state == .recording)
        #expect(fixture.model.continuation == nil)
        #expect(fixture.model.meetingID != interrupted)
        await fixture.model.stop()
    }

    @Test("dismissing only withdraws the offer")
    func dismissing() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.startAndInterrupt()
        let meetingID = try #require(fixture.model.continuation?.meetingID)

        fixture.model.dismissInterruption()

        #expect(fixture.model.state == .idle)
        #expect(fixture.model.continuation == nil)
        #expect(try await fixture.library.listMediaAssets(meetingID: meetingID).count == 1)
    }

    @Test("a new recording that fails to start keeps the interrupted one on screen")
    func failedNewRecordingKeepsTheOffer() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        await fixture.start()
        fixture.model.applyLiveEvent(.final(liveOutput("First")))
        await fixture.model.appendMarker(elapsed: 1)
        try await fixture.interrupt()
        let continuation = try #require(fixture.model.continuation)
        fixture.device.refusesSession = true

        await fixture.start()

        #expect(fixture.model.continuation == continuation)
        #expect(fixture.model.meetingID == continuation.meetingID)
        #expect(fixture.model.liveTranscriptRows.map(\.block.text) == ["First"])
        #expect(fixture.model.markers == [1])
    }

    @Test("the text before the interruption stays visible")
    func earlierLiveTextStaysVisible() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        await fixture.start()
        fixture.model.applyLiveEvent(.final(liveOutput("First")))
        try await fixture.interrupt()

        await fixture.model.continueInterruptedRecording()
        fixture.model.applyLiveEvent(.final(liveOutput("Second").shifted(by: 10)))

        #expect(fixture.model.liveTranscriptRows.map(\.block.text) == ["First", "Second"])
        await fixture.model.stop()
    }

    @Test("stopping while the recording still starts leaves no open microphone")
    func stopDuringStart() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        fixture.device.holdsSession = true
        let starting = Task { await fixture.start() }
        try await fixture.waitUntil { fixture.device.isWaitingToOpen }

        let stopping = Task { await fixture.model.stop() }
        // Gives the stop time to arrive while the start is still waiting.
        try await Task.sleep(for: .milliseconds(50))
        fixture.device.holdsSession = false
        await starting.value
        _ = await stopping.value

        #expect(!fixture.model.isActive)
        #expect(fixture.device.openSessions == 0)
        #expect(fixture.notifier.stopCount == 0)
    }

    @Test("a full disk is reported as such and not as an interruption")
    func fullDiskIsNotAnInterruption() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        await fixture.start()
        await fixture.device.emit()

        fixture.device.disk.fill()
        try await fixture.waitUntil { !fixture.model.isActive }

        #expect(fixture.model.involuntaryStop == .lowDiskSpace)
        #expect(fixture.model.state == .idle)
        #expect(fixture.model.continuation == nil)
        #expect(fixture.notifier.stopCount == 1)
    }

    @Test("live text goes behind the transcript the meeting already has")
    func liveTextExtendsTheTranscript() async throws {
        try await finalizeTwice(correcting: false) { revision, _ in
            #expect(revision.origin == .liveProvisional)
            #expect(texts(revision) == ["First", "Second"])
        }
    }

    @Test("live text behind a corrected transcript keeps the correction")
    func liveTextKeepsTheCorrection() async throws {
        try await finalizeTwice(correcting: true) { revision, editedID in
            #expect(revision.origin == .userEdit(editedID))
            #expect(texts(revision) == ["Corrected", "Second"])
        }
    }

    private func finalizeTwice(
        correcting: Bool,
        check: (TranscriptRevision, RevisionID) throws -> Void
    ) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let library = fixture.library
        let meeting = try await library.createMeeting(title: "Meeting", status: .ready)
        let finalizer = RecordingFinalizer()
        try await finalizer.finalize(
            meeting: meeting, output: liveOutput("First"),
            library: library, jobStore: fixture.jobStore
        )
        if correcting {
            let live = try await library.loadCurrentRevision(meetingID: meeting.id)
            _ = try await library.appendRevision(TranscriptMapper.revision(
                from: liveOutput("Corrected"),
                meetingID: meeting.id,
                origin: .userEdit(live.id)
            ))
        }
        let before = try await library.loadCurrentRevision(meetingID: meeting.id)

        await finalizer.reopen(meeting.id)
        try await finalizer.finalize(
            meeting: meeting, output: liveOutput("Second").shifted(by: 10),
            library: library, jobStore: fixture.jobStore
        )

        #expect(try await fixture.jobStore.list().count == 2)
        try check(try await library.loadCurrentRevision(meetingID: meeting.id), before.id)
    }
}

private func texts(_ revision: TranscriptRevision) -> [String] {
    revision.turns.flatMap(\.segments).map(\.text)
}

private func liveOutput(_ text: String) -> TranscriptOutput {
    TranscriptOutput(localeIdentifier: "de-DE", blocks: [
        TranscriptionBlock(channel: .microphone, text: text, start: 0, end: 1, words: []),
    ])
}

@MainActor
private final class Fixture {
    let root: URL
    let library: Library
    let jobStore: JobStore
    let device = FakeCaptureDevice()
    let notifier = FakeStopNotifier()
    let background = FakeBackgroundActivity()
    let model: RecordingModel

    init() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StenoContinuationTests-\(UUID().uuidString)", isDirectory: true)
        library = try Library.open(at: root)
        jobStore = try JobStore(layout: library.layout)
        model = RecordingModel(
            session: AudioSessionController(),
            transcriptionRegistry: { TranscriptionProviderRegistry(factories: [:]) },
            microphonePermissionStatus: { .authorized },
            capture: device.environment,
            stopNotifier: notifier,
            backgroundActivity: background
        )
        // Never started: the tests look at what the recording does to the
        // queue, not at what the pipeline makes of it.
        let coordinator = PipelineCoordinator(
            library: library,
            jobStore: jobStore,
            providers: [:],
            locale: Locale(identifier: "de-DE")
        )
        model.attach(
            runtime: PipelineRuntime(
                library: library,
                jobStore: jobStore,
                coordinator: coordinator
            ),
            notesSessions: MeetingNotesSessionPool(
                store: MeetingNotesStore(layout: library.layout)
            )
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func start() async {
        await model.start(
            locale: Locale(identifier: "de-DE"),
            languageWasChosenExplicitly: true
        )
    }

    func startAndInterrupt() async throws {
        await start()
        #expect(model.state == .recording)
        try await interrupt()
    }

    func interrupt() async throws {
        await device.emit()
        device.interrupt()
        try await waitUntil {
            if case .interrupted = self.model.state { return true }
            return false
        }
    }

    func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<500 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out waiting for a condition")
    }
}

/// Stands in for the audio session and the microphone of the device.
@MainActor
private final class FakeCaptureDevice {
    var refusesSession = false
    var holdsSession = false
    private(set) var isWaitingToOpen = false
    private(set) var openSessions = 0
    private var events: AsyncStream<AudioSessionEvent>.Continuation?
    private let microphones = MicrophoneBox()
    let disk = FakeDisk()

    var environment: RecordingCaptureEnvironment {
        let microphones = self.microphones
        let disk = self.disk
        return RecordingCaptureEnvironment(
            sessionEvents: { await self.makeEvents() },
            beginSession: {
                try await self.open()
                return { await self.close() }
            },
            makeMicrophone: { microphones.make() },
            makeActivityManager: { FakeActivity() },
            availableDiskBytes: { _ in disk.available }
        )
    }

    func emit() async {
        await microphones.current?.emit()
    }

    func interrupt() {
        events?.yield(.interruptionBegan(.other))
    }

    private func makeEvents() -> AsyncStream<AudioSessionEvent> {
        let (stream, continuation) = AsyncStream<AudioSessionEvent>.makeStream()
        events = continuation
        return stream
    }

    private func open() async throws {
        isWaitingToOpen = true
        defer { isWaitingToOpen = false }
        while holdsSession { try await Task.sleep(for: .milliseconds(5)) }
        guard !refusesSession else { throw FakeCaptureError.microphoneInUse }
        openSessions += 1
    }

    private func close() {
        openSessions -= 1
    }
}

private enum FakeCaptureError: Error {
    case microphoneInUse
}

private final class FakeDisk: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 3_000_000_000

    var available: Int64 { lock.withLock { bytes } }

    func fill() {
        lock.withLock { bytes = 0 }
    }

    func free() {
        lock.withLock { bytes = 3_000_000_000 }
    }
}

private final class MicrophoneBox: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: FakeMicrophone?

    var current: FakeMicrophone? { lock.withLock { latest } }

    func make() -> FakeMicrophone {
        let microphone = FakeMicrophone()
        lock.withLock { latest = microphone }
        return microphone
    }
}

private actor FakeMicrophone: RecordingMicrophone {
    nonisolated let track: AudioTrack = .microphone
    private(set) var running = false
    private var bufferHandler: AudioBufferHandler?

    func prepare() -> AVAudioFormat {
        Self.buffer().format
    }

    func start(bufferHandler: @escaping AudioBufferHandler) {
        self.bufferHandler = bufferHandler
        running = true
    }

    func stop() {
        bufferHandler = nil
        running = false
    }

    func emit() async {
        bufferHandler?(Self.buffer())
        await Task.yield()
    }

    private static func buffer() -> AVAudioPCMBuffer {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 8_000,
            channels: 1,
            interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_000)!
        buffer.frameLength = 4_000
        for frame in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData![0][frame] = frame.isMultiple(of: 2) ? 0.5 : -0.5
        }
        return buffer
    }
}

private actor FakeActivity: RecordingActivityManaging {
    func begin() {}
    func end() {}
}

@MainActor
private final class FakeStopNotifier: RecordingStopNotifying {
    private(set) var stopCount = 0

    func requestPermission() async {}
    func recordingStoppedUnexpectedly() async { stopCount += 1 }
    func withdraw() {}
}

@MainActor
private final class FakeBackgroundActivity: BackgroundActivityProviding {
    private(set) var beginCount = 0
    private(set) var openTokens: Set<BackgroundActivityToken> = []

    func begin(
        expirationHandler: @escaping @MainActor @Sendable () async -> Void
    ) -> BackgroundActivityToken? {
        beginCount += 1
        let token = BackgroundActivityToken(rawValue: beginCount)
        openTokens.insert(token)
        return token
    }

    func end(_ token: BackgroundActivityToken) {
        openTokens.remove(token)
    }
}
