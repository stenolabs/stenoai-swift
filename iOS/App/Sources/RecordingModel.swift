import Foundation
import StenoAudioCore
import StenoDomain
import StenoLibrary
import StenoPipeline
import StenoTranscription
import StenoiOSAudio

struct RecordingInterruptionLatch {
    enum Action: Equatable {
        case ignore
        case deferUntilStarted
        case stop(String)
    }

    private var pendingReason: String?

    mutating func receive(
        _ reason: String,
        while state: RecordingModel.State
    ) -> Action {
        switch state {
        case .preparing:
            if pendingReason == nil {
                pendingReason = reason
            }
            return .deferUntilStarted
        case .recording:
            return .stop(reason)
        case .idle, .interrupted, .failed:
            return .ignore
        }
    }

    mutating func takePendingReason() -> String? {
        defer { pendingReason = nil }
        return pendingReason
    }

    mutating func reset() {
        pendingReason = nil
    }
}

/// State of a running recording.
///
/// Since approval F2 this writes through the shared `RecordingSession` from
/// `StenoAudioCore`, the same one the Mac uses. That is the point of the
/// split: the track writer, the disk-space guard and the crash recovery are
/// the parts that make a recording trustworthy, and having a second iOS
/// implementation of them would mean two chances to get them subtly wrong.
@MainActor
@Observable
final class RecordingModel {
    enum State: Equatable {
        case idle
        case preparing
        case recording
        /// The system took the session away, most often an incoming call.
        case interrupted(reason: String, at: TimeInterval)
        case failed(String)
    }

    private(set) var state: State = .idle
    /// Laeuft ein Stop, teilen sich alle weiteren Aufrufer diesen Task.
    private var stopTask: Task<MeetingID?, Never>?
    /// A stop was requested and waits for the start to finish.
    private var isStopPending = false
    /// Fehler beim Schliessen der Spur, von `tearDown` gesetzt.
    private var stopFailure: String?
    private(set) var level: AudioLevel = .silence
    private(set) var elapsed: TimeInterval = 0
    private(set) var silentSeconds: TimeInterval = 0
    private(set) var isSilenceAlarming = false
    private(set) var microphonePermission: RecordPermissionStatus

    /// Projects the cumulative snapshots into chronological rows. The volatile
    /// row stays marked as such, so nobody quotes a guess.
    private var liveTranscriptFeed = LiveTranscriptFeed()
    private(set) var liveTranscriptRows: [LiveTranscriptFeed.Row] = []

    /// Why there is no live transcript, when the audio is fine.
    ///
    /// Transcription is the extra, audio is the point. A device without the
    /// speech model, or without the network to fetch it, must still record;
    /// otherwise the one irreplaceable artefact is lost over a convenience.
    private(set) var transcriptionFailure: String?

    /// The meeting being recorded into, so the rest of the app can follow it.
    private(set) var meetingID: MeetingID?

    /// Set when the session ended itself rather than being asked to.
    ///
    /// Replaces the old dropped-buffer counter: the shared session does not
    /// quietly discard audio, it stops and says why. A recording that ended
    /// for lack of disk space must not look like one the user ended.
    private(set) var involuntaryStop: RecordingStopReason?

    /// Timestamps the user marked as important. One tap, no text: the common
    /// impulse is "that mattered", not "I want to write something".
    private(set) var markers: [TimeInterval] = []

    /// Free-form notes. The note carries the why, the transcript only the what.
    var notes: String { notesSession?.text ?? "" }
    var isSavingAnnotations: Bool { notesSession?.isSaving ?? false }
    var annotationFailure: String? { notesSession?.errorMessage }
    var canEditAnnotations: Bool { notesSession != nil }

    /// Set after an interruption, until the recording is picked up again, a
    /// new one starts, or the user dismisses the offer.
    private(set) var continuation: RecordingContinuation?

    private let capture: RecordingCaptureEnvironment
    private let stopNotifier: any RecordingStopNotifying
    private let backgroundActivity: any BackgroundActivityProviding
    private var stoppedRecordingDuration: TimeInterval?
    private var currentRun: RecordingContinuation?
    /// Where this run begins on the meeting's timeline. Zero for a new
    /// meeting, the end of the existing audio when it continues one.
    private var timelineOffset: TimeInterval = 0
    private var continuesMeeting = false
    /// Finished live text of the runs before this one. Each run has its own
    /// feed, because a feed keeps only what its recognizer reports.
    private var earlierLiveRows: [LiveTranscriptFeed.Row] = []
    private var startTask: Task<Void, Never>?
    /// The system's microphone prompt is on screen. It can stay there for any
    /// length of time, so a stop must not wait for it.
    private var isAskingForMicrophone = false
    private var stopWasRequestedWhileAsking = false
    private var isSavingAfterUnexpectedStop = false
    private let finalizer: RecordingFinalizer
    private let microphonePermissionStatus: @MainActor () -> RecordPermissionStatus
    private let microphonePermissionRequest: @MainActor () async -> RecordPermissionStatus
    /// Als Quelle statt als Wert: der Nutzer kann den Live-Adapter in den
    /// Einstellungen freischalten, und das soll beim naechsten Aufnahmestart
    /// wirken, nicht erst beim naechsten App-Start.
    private let transcriptionRegistrySource: @MainActor () -> TranscriptionProviderRegistry
    private var runtime: PipelineRuntime?
    private var notesSessions: MeetingNotesSessionPool?
    private var session: RecordingSession?
    private var micSource: (any RecordingMicrophone)?
    private var endAudioSession: RecordingCaptureEnvironment.EndSession?
    private var notesSession: MeetingNotesEditingSession?
    private var startedAt: Date?
    private var silence = SilenceMonitor()
    private var interruptionLatch = RecordingInterruptionLatch()
    var didBecomeIdle: (@MainActor @Sendable () -> Void)?

    private var liveTask: Task<TranscriptOutput?, Never>?
    private var tickTask: Task<Void, Never>?
    private var sessionEventTask: Task<Void, Never>?

    init(
        session: AudioSessionController,
        finalizer: RecordingFinalizer = RecordingFinalizer(),
        transcriptionRegistry: @escaping @MainActor () -> TranscriptionProviderRegistry = { .appleOnly },
        microphonePermissionStatus: @escaping @MainActor () -> RecordPermissionStatus = {
            RecordPermission.status()
        },
        microphonePermissionRequest: @escaping @MainActor () async -> RecordPermissionStatus = {
            await RecordPermission.request()
        },
        capture: RecordingCaptureEnvironment? = nil,
        stopNotifier: (any RecordingStopNotifying)? = nil,
        backgroundActivity: (any BackgroundActivityProviding)? = nil
    ) {
        self.capture = capture ?? .live(session)
        self.stopNotifier = stopNotifier ?? SystemRecordingStopNotifier()
        self.backgroundActivity = backgroundActivity ?? UIKitBackgroundActivityProvider()
        self.finalizer = finalizer
        transcriptionRegistrySource = transcriptionRegistry
        self.microphonePermissionStatus = microphonePermissionStatus
        self.microphonePermissionRequest = microphonePermissionRequest
        microphonePermission = microphonePermissionStatus()
    }

    /// Handed over once the library is open. Without it there is nowhere to
    /// write, and the record button stays inert rather than pretending.
    func attach(
        runtime: PipelineRuntime,
        notesSessions: MeetingNotesSessionPool
    ) {
        self.runtime = runtime
        self.notesSessions = notesSessions
    }

    /// Removes recording access to a pipeline that is about to be replaced.
    ///
    /// This must stay synchronous on the main actor: after the active-state
    /// check no other task may start a recording before the old runtime is
    /// detached. A running or preparing recording keeps its runtime until its
    /// normal stop path has preserved the original audio.
    @discardableResult
    func detachRuntimeIfIdle() -> Bool {
        guard !isActive else { return false }
        runtime = nil
        return true
    }

    var canRecord: Bool { runtime != nil }

    var isActive: Bool {
        switch state {
        case .recording, .preparing: true
        case .idle, .interrupted, .failed: false
        }
    }

    /// Also while the recording is still starting. Only the system's
    /// microphone prompt has to be answered first.
    var canStop: Bool {
        isActive && stopTask == nil && !isStopPending && !isAskingForMicrophone
    }

    private var isCapturing: Bool { state == .recording && stopTask == nil }

    // MARK: - Lifecycle

    /// Starts capture, then attaches transcription to it.
    ///
    /// The order is the point, and it follows the Mac
    /// (`steno-macos/App/Sources/AppModel.swift:305-355`): the recogniser
    /// lives in its own task, so an unavailable model, a missing download or
    /// an unsupported language costs the transcript and nothing else. Only a
    /// failure of the audio path itself fails the run.
    func start(
        locale: Locale,
        languageWasChosenExplicitly: Bool,
        plan: TranscriptionPlan = TranscriptionPlan(
            liveProviderID: .apple,
            finalProviderID: .apple
        )
    ) async {
        await begin(
            continuing: nil,
            locale: locale,
            languageWasChosenExplicitly: languageWasChosenExplicitly,
            plan: plan
        )
    }

    /// Picks an interrupted recording up again in the same meeting.
    ///
    /// The interrupted track stays the closed original it already is. The new
    /// audio becomes a further track behind it on the meeting's timeline, the
    /// same way the Mac continues a recording.
    func continueInterruptedRecording() async {
        guard let continuation else { return }
        await begin(
            continuing: continuation.meetingID,
            locale: continuation.locale,
            languageWasChosenExplicitly: continuation.languageWasChosenExplicitly,
            plan: continuation.plan
        )
    }

    /// The user is looking at the app, so the notification has done its job.
    func withdrawStopNotification() {
        stopNotifier.withdraw()
    }

    /// Declines to continue. The recorded audio is not affected.
    func dismissInterruption() {
        guard !isActive else { return }
        continuation = nil
        if case .interrupted = state { state = .idle }
        stopNotifier.withdraw()
    }

    /// The user has read why the last recording ended by itself.
    func dismissInvoluntaryStop() {
        guard !isActive else { return }
        involuntaryStop = nil
        stopNotifier.withdraw()
    }

    private func begin(
        continuing existingMeetingID: MeetingID?,
        locale: Locale,
        languageWasChosenExplicitly: Bool,
        plan: TranscriptionPlan
    ) async {
        guard !isActive, let runtime, let notesSessions else { return }
        state = .preparing
        stopWasRequestedWhileAsking = false
        interruptionLatch.reset()
        let task = Task {
            await performStart(
                continuing: existingMeetingID,
                locale: locale,
                languageWasChosenExplicitly: languageWasChosenExplicitly,
                plan: plan,
                runtime: runtime,
                notesSessions: notesSessions
            )
        }
        startTask = task
        await task.value
        if startTask == task { startTask = nil }
    }

    private func performStart(
        continuing existingMeetingID: MeetingID?,
        locale: Locale,
        languageWasChosenExplicitly: Bool,
        plan: TranscriptionPlan,
        runtime: PipelineRuntime,
        notesSessions: MeetingNotesSessionPool
    ) async {
        // Die Freigabe gehoert in den Aufnahmeweg, nicht nur ins
        // Diagnosefenster. Der Aufnahmeknopf ist der erste Weg, den eine
        // frische Installation nimmt; ohne diese Pruefung legte er ein
        // Meeting an und scheiterte erst danach, oder schrieb eine Spur
        // ohne nutzbares Eingangssignal. `configure()` und `activate()`
        // ersetzen sie nicht: eine Sitzung laesst sich auch ohne erteilte
        // Freigabe aufsetzen.
        var permission = microphonePermissionStatus()
        microphonePermission = permission
        if permission == .notDetermined {
            isAskingForMicrophone = true
            permission = await microphonePermissionRequest()
            isAskingForMicrophone = false
            microphonePermission = permission
        }
        guard permission == .authorized else {
            state = .failed(Self.microphoneDeniedMessage)
            didBecomeIdle?()
            return
        }
        if stopWasRequestedWhileAsking {
            state = .idle
            didBecomeIdle?()
            return
        }
        transcriptionFailure = nil
        involuntaryStop = nil
        // Set once a continued recording captures: from then on there is audio
        // to save, even if the start fails after all.
        var continuationIsCapturing = false
        var newlyMarkedMeetingID: MeetingID?

        do {
            let sessionEvents = await capture.sessionEvents()
            observeSessionEvents(sessionEvents)
            endAudioSession = try await capture.beginSession()

            let meeting: Meeting
            let offset: TimeInterval
            if let existingMeetingID {
                meeting = try await runtime.library.loadMeeting(existingMeetingID)
                offset = AppendedTimeline.timelineEnd(
                    of: try await runtime.library.listMediaAssets(
                        meetingID: existingMeetingID
                    )
                )
            } else {
                meeting = try await createRecordingMeeting(
                    in: runtime.library,
                    locale: locale,
                    languageWasChosenExplicitly: languageWasChosenExplicitly,
                    transcriptionPlan: plan
                )
                offset = 0
            }
            // Capture directory inside the meeting folder, exactly as on the
            // Mac: after a crash the tracks sit in the library and are adopted
            // on the next launch instead of stranding in a temp directory.
            let captureDirectory = await runtime.library.layout
                .captureDirectory(meeting.id)

            let source = capture.makeMicrophone()
            let session = RecordingSession(
                meetingID: meeting.id,
                library: runtime.library,
                outputDirectory: captureDirectory,
                // One track. There is no system audio on iOS, so every voice
                // in the room lands on the microphone and telling them apart
                // is the diarisation's job.
                sources: [.microphone: source],
                activityManager: capture.makeActivityManager(),
                availableDiskBytes: capture.availableDiskBytes
            )
            if let existingMeetingID {
                // Before the microphone opens, so a crash at any later point
                // leads to a final run over all tracks. Only matters after a
                // crash, so failing to note it must not prevent the capture.
                let isNew = try? CaptureRecovery.requireFinalization(
                    layout: runtime.library.layout,
                    meetingID: existingMeetingID
                )
                if isNew == true { newlyMarkedMeetingID = existingMeetingID }
            }
            try await session.start()

            self.session = session
            micSource = source
            meetingID = meeting.id
            currentRun = RecordingContinuation(
                meetingID: meeting.id,
                locale: locale,
                languageWasChosenExplicitly: languageWasChosenExplicitly,
                plan: plan
            )
            timelineOffset = offset
            continuesMeeting = existingMeetingID != nil
            // Only now, too: until audio is being written, everything shown
            // and offered still belongs to the previous recording.
            if existingMeetingID == nil {
                earlierLiveRows = []
                markers = []
                notesSession = nil
            } else {
                earlierLiveRows = liveTranscriptRows.filter { $0.kind == .final }
                continuationIsCapturing = true
            }
            liveTranscriptFeed = LiveTranscriptFeed()
            publishLiveTranscriptRows()
            if existingMeetingID != nil {
                await finalizer.reopen(meeting.id)
                _ = try await runtime.library.updateMeetingStatus(meeting.id, to: .recording)
            }

            do {
                let stream = try await session.liveAudioEvents(for: .microphone)
                let provider = try transcriptionRegistrySource().resolve(
                    plan.liveProviderID,
                    for: .micTrack
                )
                startTranscribing(
                    from: stream,
                    provider: provider,
                    locale: locale,
                    timelineOffset: timelineOffset
                )
            } catch {
                noteTranscriptionFailure(error)
            }

            let now = Date()
            // Continued recordings count on from the audio that exists, so the
            // clock and the markers match the meeting's timeline.
            startedAt = now.addingTimeInterval(-timelineOffset)
            elapsed = timelineOffset
            silence = SilenceMonitor()
            silence.begin(at: now)
            startTicking()
            state = .recording
            continuation = nil
            stopNotifier.withdraw()
            Task { [stopNotifier] in await stopNotifier.requestPermission() }
            if let pendingReason = interruptionLatch.takePendingReason() {
                await stopForInterruption(pendingReason)
                return
            }
            let annotations = await notesSessions.session(for: meeting.id)
            if isCapturing, self.session === session {
                notesSession = annotations
            }
        } catch {
            // The state changes last: until the capture is closed, nothing else
            // may start or continue.
            if continuationIsCapturing, let existingMeetingID {
                _ = await performStop(meetingID: existingMeetingID, runtime: runtime)
                if state == .idle { state = .failed(error.localizedDescription) }
            } else {
                await tearDown()
                if let newlyMarkedMeetingID {
                    try? CaptureRecovery.withdrawFinalization(
                        layout: runtime.library.layout,
                        meetingID: newlyMarkedMeetingID
                    )
                }
                state = .failed(error.localizedDescription)
                didBecomeIdle?()
            }
        }
    }

    /// Reads the system value only. Returning from Settings must never
    /// reconfigure or deactivate an audio session that is recording.
    func refreshMicrophonePermission() {
        microphonePermission = microphonePermissionStatus()
        if microphonePermission == .authorized,
           state == .failed(Self.microphoneDeniedMessage)
        {
            state = .idle
        }
    }

    /// Creates the durable meeting record before capture starts.
    ///
    /// The effective recognizer locale is persisted only when it came from an
    /// explicit app language choice. A derived fallback remains useful for the
    /// live recognizer, but must not become a claimed user choice in exports.
    func createRecordingMeeting(
        in library: Library,
        locale: Locale,
        languageWasChosenExplicitly: Bool,
        transcriptionPlan: TranscriptionPlan = TranscriptionPlan(
            liveProviderID: .apple,
            finalProviderID: .apple
        )
    ) async throws -> Meeting {
        let sourceLocale: MeetingSourceLocale? = if languageWasChosenExplicitly {
            try MeetingSourceLocale(
                localeIdentifier: locale.identifier,
                origin: .explicit
            )
        } else {
            nil
        }
        return try await library.createMeeting(
            title: Self.defaultTitle(),
            status: .recording,
            sourceLocale: sourceLocale,
            transcriptionPlan: transcriptionPlan
        )
    }

    /// Stops, then saves what the live run understood.
    ///
    /// The provisional revision is marked `.liveProvisional` and a final ASR
    /// job is queued, same as the Mac: the live text is a catch-up aid and
    /// gets corrected by the proper run, but losing it entirely because the
    /// proper run has not happened yet would be worse.
    ///
    /// Returns the meeting once it is saved, and only to the caller whose
    /// request ended the recording. Nil if it ended by itself or failed.
    @discardableResult
    func stop() async -> MeetingID? {
        if isAskingForMicrophone {
            stopWasRequestedWhileAsking = true
            return nil
        }
        // Stopping a recording that is still starting has to wait for it.
        // Otherwise there is nothing to stop yet, and the start goes on to
        // open the microphone after the user asked for the opposite.
        if state == .preparing, let startTask {
            isStopPending = true
            await startTask.value
            isStopPending = false
        }
        // Ein gemeinsamer Task statt eines Zustands: der Hauptaktor gibt an
        // jedem `await` ab, und es gibt jetzt zwei Aufrufer - den Knopf und
        // die Erkennung einer selbsttaetig beendeten Sitzung. Ohne das
        // haengten zwei Laeufe dieselbe Live-Ausgabe als eigene Revision an
        // und reihten je einen Final-ASR-Job ein. Der Zweite wartet hier auf
        // den Ersten und ist danach fertig.
        if let stopTask {
            _ = await stopTask.value
            return nil
        }
        // Nothing runs, or the start being waited for above has failed.
        guard state == .recording, let recordedMeeting = meetingID, let runtime else {
            return nil
        }
        let task = Task { await performStop(meetingID: recordedMeeting, runtime: runtime) }
        stopTask = task
        return await task.value
    }

    private func performStop(
        meetingID recordedMeeting: MeetingID,
        runtime: PipelineRuntime
    ) async -> MeetingID? {
        stopFailure = nil
        let output = await tearDown()
        await finishAnnotations()
        var failure = stopFailure
        do {
            if stopFailure != nil {
                _ = try await runtime.library.updateMeetingStatus(recordedMeeting, to: .interrupted)
                let recovery = try await CaptureRecovery.run(
                    library: runtime.library, jobStore: runtime.jobStore,
                    onlyMeetingID: recordedMeeting, scheduleJobs: false
                )
                if let failure = recovery.failures.first(where: { !($0.error is CaptureRecovery.AdoptionRefusal) }) {
                    throw failure.error
                }
            }
            let meeting = try await runtime.library.loadMeeting(recordedMeeting)
            try await finalizer.finalize(
                meeting: meeting,
                output: output,
                // The question whether a short recording is worth
                // processing is for a deliberate stop of a new one. After
                // an interruption nobody decided anything, and a continued
                // meeting is worth it already.
                recordedDuration: stopFailure == nil && involuntaryStop == nil
                    && !isSavingAfterUnexpectedStop && !continuesMeeting
                    ? stoppedRecordingDuration
                    : nil,
                library: runtime.library,
                jobStore: runtime.jobStore
            )
            try CaptureRecovery.completeFinalization(layout: runtime.library.layout, meetingID: recordedMeeting)
        } catch {
            failure = error.localizedDescription
        }

        // Together with the state, without a suspension in between: whoever
        // sees the recording end may start the next one.
        stopTask = nil
        if let failure {
            state = .failed(failure)
        } else {
            state = .idle
        }
        let completedMeeting = failure == nil && involuntaryStop == nil
            && !isSavingAfterUnexpectedStop
            ? recordedMeeting
            : nil
        elapsed = 0
        startedAt = nil
        didBecomeIdle?()
        return completedMeeting
    }

    /// Marks the current moment. One tap, and it must work while recording.
    func mark() async {
        guard case .recording = state, let startedAt else { return }
        await appendMarker(elapsed: Date().timeIntervalSince(startedAt))
    }

    func prepareAnnotations(
        meetingID: MeetingID,
        store: any MeetingNotesPersistence
    ) async {
        await prepareAnnotations(
            meetingID: meetingID,
            sessions: MeetingNotesSessionPool(store: store)
        )
    }

    func prepareAnnotations(
        meetingID: MeetingID,
        sessions: MeetingNotesSessionPool
    ) async {
        notesSession = await sessions.session(for: meetingID)
    }

    func updateNotes(_ value: String) {
        notesSession?.update(value)
    }

    func appendMarker(elapsed: TimeInterval) async {
        guard let notesSession else { return }
        markers.append(elapsed)
        await notesSession.appendMarker(elapsed: elapsed)
    }

    func finishAnnotations() async {
        await notesSession?.flush()
    }

    // MARK: - Transcription

    private func startTranscribing(
        from stream: LiveAudioEventStream,
        provider: any TranscriptionProvider,
        locale: Locale,
        timelineOffset: TimeInterval
    ) {
        // No progress handler any more: since the onboarding work the provider
        // does not install models, `ModelInstallationCoordinator` does, with
        // explicit consent and checksums. A missing model now arrives as a
        // transcription failure, which this screen already reports correctly
        // while the recording keeps running.

        // Detached, as on the Mac: a plain `Task` would inherit this model's
        // MainActor isolation and push every audio buffer through the main
        // thread, several times a second for the length of a meeting.
        liveTask = Task.detached { [weak self] in
            var live: (any LiveTranscriptionSession)?
            var eventTask: Task<Void, Never>?
            var unavailable = false
            var segmentOffset = timelineOffset
            var outputs: [TranscriptOutput] = []

            for await audioEvent in stream.stream {
                switch audioEvent {
                case let .buffer(owned):
                    let buffer = owned.buffer
                    if live == nil, !unavailable {
                        do {
                            let created = try await provider.liveSession(
                                format: AudioFormat(buffer.format),
                                locale: locale
                            )
                            let offset = segmentOffset
                            live = created
                            eventTask = Task { [weak self] in
                                for await event in created.events {
                                    await self?.applyLiveEvent(event.shifted(by: offset))
                                }
                            }
                        } catch {
                            unavailable = true
                            await self?.noteTranscriptionFailure(error)
                        }
                    }
                    guard let live else { continue }
                    guard let buffer = try? AudioBuffer(copying: buffer) else { continue }
                    await live.append(buffer)
                case .gapStarted:
                    if let live, let output = try? await live.finish() {
                        await eventTask?.value
                        outputs.append(output.shifted(by: segmentOffset))
                    } else {
                        eventTask?.cancel()
                    }
                    live = nil
                    eventTask = nil
                    await self?.clearVolatileTranscript()
                case let .gapEnded(at):
                    segmentOffset = timelineOffset + at
                }
            }

            if let live, let output = try? await live.finish() {
                await eventTask?.value
                outputs.append(output.shifted(by: segmentOffset))
            } else {
                eventTask?.cancel()
            }
            guard !outputs.isEmpty else { return nil }
            return TranscriptOutput(
                localeIdentifier: outputs[0].localeIdentifier,
                blocks: outputs.flatMap(\.blocks).sorted { $0.start < $1.start }
            )
        }
    }

    private func clearVolatileTranscript() {
        liveTranscriptFeed.clearVolatile(for: .microphone)
        publishLiveTranscriptRows()
    }

    private func noteTranscriptionFailure(_ error: Error) {
        transcriptionFailure = error.localizedDescription
    }

    func applyLiveEvent(_ event: TranscriptionEvent) {
        liveTranscriptFeed.apply(event, for: .microphone)
        publishLiveTranscriptRows()
    }

    private func publishLiveTranscriptRows() {
        // The shared feed groups the latest final and current hypothesis for
        // the Mac's catch-up view. The iPhone reads as a continuous transcript,
        // including when recognition publishes another block after unlocking.
        liveTranscriptRows = earlierLiveRows + liveTranscriptFeed.rows.sorted { lhs, rhs in
            if lhs.block.start != rhs.block.start { return lhs.block.start < rhs.block.start }
            if lhs.block.end != rhs.block.end { return lhs.block.end < rhs.block.end }
            if lhs.block.channel != rhs.block.channel {
                return lhs.block.channel.rawValue < rhs.block.channel.rawValue
            }
            if lhs.kind != rhs.kind { return lhs.kind == .final }
            return lhs.block.text < rhs.block.text
        }
    }

    // MARK: - Internals

    /// Stops everything and returns whatever the live run produced.
    @discardableResult
    private func tearDown() async -> TranscriptOutput? {
        tickTask?.cancel()
        tickTask = nil
        sessionEventTask?.cancel()
        sessionEventTask = nil

        // Stopping the session closes the live stream, which ends the
        // transcription task by itself. Cancelling it instead would throw away
        // the final text it is in the middle of producing.
        //
        // Scheitert das Schliessen, Registrieren oder Fortschreiben des
        // Meetings, muss der Fehler sichtbar werden: dann gibt es keine
        // registrierte Originalspur, der Final-ASR-Lauf scheitert spaeter -
        // und mit einem verschluckten Fehler saehe die Aufnahme genau so
        // aus, als waere sie gelungen.
        stoppedRecordingDuration = nil
        do {
            if let result = try await session?.stop() {
                if result.stopReason != .requested {
                    involuntaryStop = result.stopReason
                } else {
                    stoppedRecordingDuration = result.assets.values.compactMap(\.duration).max()
                }
            }
        } catch {
            // Nicht hier melden: `start()` raeumt ueber denselben Weg ab und
            // haette dann seine aussagekraeftigere Meldung ueberschrieben.
            // `performStop` entscheidet, was der Nutzer liest.
            stopFailure = error.localizedDescription
        }
        session = nil
        micSource = nil
        interruptionLatch.reset()

        let output = await liveTask?.value
        liveTask = nil

        if let endAudioSession {
            self.endAudioSession = nil
            await endAudioSession()
        }
        level = .silence
        liveTranscriptFeed.clearVolatile(for: .microphone)
        publishLiveTranscriptRows()
        silence.stop()
        silentSeconds = 0
        isSilenceAlarming = false
        return output
    }

    private func startTicking() {
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard let self else { return }
                await self.tick()
            }
        }
    }

    private func tick() async {
        guard let session, let micSource, isMonitoring(session) else { return }
        let now = Date()
        // Zuerst der Endzustand, dann erst Pegel und Zeit. Die Sitzung
        // beendet sich selbst, wenn der Platz knapp wird, ein Writer
        // scheitert oder der Ringpuffer ueberlaeuft. Ohne diese Pruefung
        // liefen roter Punkt und Laufzeit weiter, und der Nutzer hielt die
        // folgenden Minuten fuer aufgenommen - der Fehler faellt erst beim
        // Abhoeren auf, wenn die Besprechung vorbei ist.
        let sessionState = await session.state
        guard isMonitoring(session) else { return }
        if sessionState.isTerminal {
            await finishAfterSelfStop()
            return
        }
        // The session is closing itself and has already stopped the
        // microphone. The next tick reports why.
        if sessionState == .stopping { return }
        let microphoneIsRunning = await micSource.running
        guard isMonitoring(session) else { return }
        if !microphoneIsRunning {
            await handleInterruption(
                String(localized: "the microphone could not restart after its audio configuration changed")
            )
            return
        }
        // The level comes from the session rather than a second tap: two taps
        // on one input node is how you get a silent recording.
        let currentLevel = AudioLevel(await session.levels(for: .microphone))
        guard isMonitoring(session) else { return }
        if let startedAt {
            elapsed = now.timeIntervalSince(startedAt)
        }
        level = currentLevel
        silence.update(currentLevel, at: now)
        silentSeconds = silence.silentSeconds(at: now) ?? 0
        isSilenceAlarming = silence.isAlarming(at: now)
    }

    private func isMonitoring(_ session: RecordingSession) -> Bool {
        !Task.isCancelled && isCapturing && self.session === session
    }

    /// Die Sitzung hat von sich aus aufgehoert. Denselben Weg nehmen wie ein
    /// gewollter Stop, damit das bereits Aufgenommene und das Live-Transkript
    /// erhalten bleiben - nur ohne den Knopf.
    ///
    /// `tearDown()` setzt `involuntaryStop` aus dem `stopReason` der Sitzung, die
    /// Oberflaeche zeigt den Grund also von selbst.
    private func finishAfterSelfStop() async {
        guard isActive, canStopUnexpectedly else { return }
        await saveAfterUnexpectedStop()
    }

    /// False once a stop is under way, wanted or not. The microphone goes quiet
    /// during every stop, and a check that was already running would report
    /// exactly that as an interruption.
    private var canStopUnexpectedly: Bool {
        stopTask == nil && !isSavingAfterUnexpectedStop
    }

    /// Notifies first and saves second: behind a locked screen the app may be
    /// suspended soon after it lost the audio session.
    private func saveAfterUnexpectedStop() async {
        let backgroundTime = RecordingSaveBackgroundTime(provider: backgroundActivity)
        backgroundTime.begin()
        isSavingAfterUnexpectedStop = true
        defer { isSavingAfterUnexpectedStop = false }
        await stopNotifier.recordingStoppedUnexpectedly()
        await stop()
        backgroundTime.end()
    }

    /// An interruption ends the run rather than pretending to continue.
    ///
    /// The session is gone at this point; carrying on would produce a
    /// recording with a hole in it that nothing later can detect. What is
    /// already written stays written, which is why the message says so.
    private func observeSessionEvents(_ stream: AsyncStream<AudioSessionEvent>) {
        sessionEventTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                switch event {
                case .interruptionBegan(let reason):
                    await self.handleInterruption(describing(reason))
                case .routeChanged(let reason) where reason.endsCurrentCapture:
                    await self.handleInterruption(String(localized: "input device changed"))
                case .mediaServicesWereReset:
                    await self.handleInterruption(String(localized: "audio services restarted"))
                case .routeChanged, .interruptionEnded:
                    continue
                }
            }
        }
    }

    private func handleInterruption(_ reason: String) async {
        switch interruptionLatch.receive(reason, while: state) {
        case .ignore, .deferUntilStarted:
            return
        case .stop(let reason):
            await stopForInterruption(reason)
        }
    }

    private func stopForInterruption(_ reason: String) async {
        guard canStopUnexpectedly else { return }
        let at = elapsed
        await saveAfterUnexpectedStop()
        // Nur wenn der Stop durchkam. Scheiterte das Schliessen oder
        // Registrieren der Spur, hat `performStop` den Grund gesetzt, und
        // "Audio bis \(at) ist intakt" waere dann eine Zusicherung, fuer
        // die es womoeglich gar keine registrierte Originalspur gibt.
        // A recording started in the meantime keeps its own state, too.
        guard state == .idle else { return }
        // The session had already ended for a reason of its own, such as a
        // full disk. That reason is on screen, and continuing would not help.
        guard involuntaryStop == nil else { return }
        continuation = currentRun
        state = .interrupted(reason: reason, at: at)
    }

    /// Sagt, was zu tun ist. "Zugriff verweigert" allein laesst den Nutzer
    /// auf dem Aufnahmebildschirm stehen, ohne den Ort zu kennen, an dem er
    /// es aendern kann.
    static let microphoneDeniedMessage = String(localized: "Steno may not use the microphone. Allow it in Settings under Privacy and Security, then Microphone.")

    private static func defaultTitle() -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return String(localized: "Recording \(formatter.string(from: Date()))")
    }
}

private func describing(_ reason: AudioInterruptionReason) -> String {
    switch reason {
    case .builtInMicMuted: String(localized: "the microphone was muted")
    case .other: String(localized: "another app or a call took the microphone")
    }
}

/// Formats a duration as hh:mm:ss for a glance of under three seconds.
func durationText(_ interval: TimeInterval) -> String {
    let total = Int(interval)
    return String(
        format: "%02d:%02d:%02d",
        total / 3600,
        (total % 3600) / 60,
        total % 60
    )
}
