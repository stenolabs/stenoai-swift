import StenoAudioCore
import StenoTranscription
import StenoiOSAudio
import SwiftUI
import UIKit

/// The recording screen, for phone and tablet.
///
/// Built to be consulted, not watched: during a meeting the device lies on the
/// table and gets glances of one to three seconds, one-handed. The controls
/// reflect that interaction model and include what is deliberately absent:
///
/// - No pause button. Forgetting to resume destroys the recording, and a
///   control whose omission is that costly does not belong here.
/// - No speaker names while recording. There is only one channel; a guessed
///   name would create exactly the false certainty the final run corrects.
/// - No live summary, no waveform, no animation beyond the level. Movement
///   draws the eye and says nothing the level does not.
/// - No sounds, and no notifications while the app is in front. A banner over
///   a shared screen would be worse than most problems it reports. The one
///   exception is a recording that ended on its own behind a locked screen or
///   another app: nothing else would tell the user, and every further minute
///   is lost. See `SystemRecordingStopNotifier`.
///
/// Width changes the arrangement, never the content. On a wide screen the
/// controls stop being stretched across an arm's length of glass and the text
/// keeps a readable measure; nothing appears that a phone does not get.
struct RecordingView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var notesFocused: Bool
    let router: NavigationRouter

    /// The longest line of text still comfortable to read, and the width the
    /// controls stop growing at. Beyond this a wider window only adds margin.
    private static let readableWidth: CGFloat = 720

    private var model: RecordingModel { app.recording }
    private var isWide: Bool { sizeClass == .regular }
    private var usesHorizontalHeaderLayout: Bool {
        isWide && IOSAdaptiveStackAxis.axis(for: dynamicTypeSize) == .horizontal
    }

    @ViewBuilder
    var body: some View {
        switch app.startupState {
        case .opening:
            IOSStartupOpeningView()
        case .failed(let failure):
            IOSStartupFailedView(failure: failure) {
                await app.retryStartup()
            }
        case .ready:
            recordingContent
        }
    }

    private var recordingContent: some View {
        VStack(spacing: 0) {
            if let meetingID = model.meetingID {
                ShortRecordingBanner(meetingID: meetingID)
            }
            header
            transcript
            footer
        }
        .navigationTitle("Recording")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active else { return }
            model.refreshMicrophonePermission()
        }
    }

    // MARK: - Header: state, duration, level

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            if usesHorizontalHeaderLayout {
                // Side by side: a level meter drawn across a full iPad column
                // is a line, not a meter - the shape of the movement is the
                // whole information, and stretching it flattens it away.
                HStack(alignment: .center, spacing: 24) {
                    timer
                    LevelMeter(level: model.level, isActive: isRecording)
                        .frame(maxWidth: 320)
                }
            } else {
                timer
                LevelMeter(level: model.level, isActive: isRecording)
            }

            if let message = statusMessage {
                Label(message.text, systemImage: message.symbol)
                    .font(.subheadline)
                    .foregroundStyle(message.tint)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if app.canContinueInterruptedRecording {
                Button {
                    Task { await app.continueInterruptedRecording() }
                } label: {
                    Label("Continue recording", systemImage: "record.circle")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityHint("Records on in the same meeting.")
                .accessibilityIdentifier("recording-continue")
            }

            if MicrophonePermissionPresentation.action(
                for: model.microphonePermission
            ) == .openSettings {
                Text(MicrophonePermissionPresentation.deniedExplanation)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    openURL(MicrophonePermissionPresentation.settingsURL)
                } label: {
                    Text(MicrophonePermissionPresentation.openSettingsTitle)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityHint(
                    Text(MicrophonePermissionPresentation.openSettingsHint)
                )
                .accessibilityIdentifier("recording-open-microphone-settings")
            }

            if !model.isActive,
               !app.language.recordingSelection.effectiveLocaleWasChosenExplicitly,
               !app.language.available.isEmpty {
                inlineLanguageMenu
            } else if app.models.isReady(for: app.language.locale) == false {
                Button("Open audio readiness") { router.openSettings(.audioReadiness) }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
            }
        }
        .frame(maxWidth: Self.readableWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var inlineLanguageMenu: some View {
        Menu {
            Button {
                Task { await app.setLanguage(app.language.locale.identifier) }
            } label: {
                Label("Confirm \(app.language.selectedDisplayName)", systemImage: "checkmark.circle")
            }
            Divider()
            ForEach(app.language.available, id: \.identifier) { locale in
                Button {
                    Task { await app.setLanguage(locale.identifier) }
                } label: {
                    if locale.identifier.caseInsensitiveCompare(app.language.locale.identifier) == .orderedSame {
                        Label(app.language.displayName(locale), systemImage: "checkmark")
                    } else {
                        Text(app.language.displayName(locale))
                    }
                }
            }
            Divider()
            Button {
                router.openSettings(.audioReadiness)
            } label: {
                Label("Audio readiness", systemImage: "waveform")
            }
        } label: {
            Label("Confirm transcription language", systemImage: "globe")
                .font(.subheadline.weight(.medium))
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .disabled(!app.canChangeLanguage)
    }

    private var timer: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(isRecording ? .red : .secondary)
                .frame(width: 12, height: 12)
            Text(durationText(model.elapsed))
                .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                .monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(RecordingAccessibilityPresentation.durationLabel))
        .accessibilityValue(RecordingAccessibilityPresentation.durationValue(for: model.elapsed))
    }

    private var isRecording: Bool {
        if case .recording = model.state { return true }
        return false
    }

    private struct StatusMessage {
        let text: String
        let symbol: String
        let tint: Color
    }

    private var statusMessage: StatusMessage? {
        // The dead microphone is the worst outcome, so it outranks everything
        // else that could be shown here.
        if model.isSilenceAlarming, isRecording {
            return StatusMessage(
                text: String(localized: "Nothing heard for \(Int(model.silentSeconds)) seconds. Check the microphone."),
                symbol: "mic.slash",
                tint: .red
            )
        }
        switch model.state {
        case .interrupted(let reason, let at):
            return StatusMessage(
                text: String(localized: "Interrupted because \(reason). Audio up to \(durationText(at)) is intact."),
                symbol: "exclamationmark.triangle.fill",
                tint: .orange
            )
        case .failed(let message):
            return StatusMessage(
                text: message,
                symbol: "xmark.octagon.fill",
                tint: .red
            )
        case .preparing:
            return StatusMessage(
                text: String(localized: "Preparing to record…"),
                symbol: "hourglass",
                tint: .secondary
            )
        case .idle, .recording:
            // Ranked below the states above but above the buffer counter: the
            // audio is fine, so this is a loss of comfort, not of the meeting.
            // Der beendete Lauf zuerst. Er schlaegt den fehlenden Live-Text,
            // weil "Recording. No live transcript" den Nutzer weiter in ein
            // Mikrofon sprechen liesse, das nichts mehr schreibt. Faellt
            // beides zusammen - erst ASR weg, dann Platte voll -, ist das
            // Ende die Nachricht.
            // The session ends itself before it would lose audio, so this is
            // never "some samples went missing" but always "the run is over".
            if let reason = model.involuntaryStop {
                return StatusMessage(
                    text: RecordingPresentation.involuntaryStopText(reason),
                    symbol: "exclamationmark.triangle.fill",
                    tint: .red
                )
            }
            if let message = RecordingPresentation.modelMessage(
                isRecording: isRecording,
                transcriptionFailure: model.transcriptionFailure,
                modelReady: app.models.isReady(for: app.language.locale)
            ) {
                return StatusMessage(
                    text: String(localized: message),
                    symbol: "text.badge.xmark",
                    tint: .orange
                )
            }
            // Zuletzt, weil es nichts verhindert - aber vor der ersten
            // Aufnahme, weil danach der Schaden schon da ist: eine falsch
            // erkannte Sprache liest sich plausibel und faellt oft erst
            // Tage spaeter auf.
            if !app.language.recordingSelection.effectiveLocaleWasChosenExplicitly,
               !app.language.available.isEmpty {
                return StatusMessage(
                    text: String(localized: "Transcription language is guessed as \(app.language.selectedDisplayName). Confirm it under Audio readiness before you rely on a transcript."),
                    symbol: "questionmark.circle",
                    tint: .orange
                )
            }
            return nil
        }
    }

    // MARK: - Transcript

    @ViewBuilder
    private var transcript: some View {
        if model.liveTranscriptRows.isEmpty {
            // Kept out of the scroll view: with a bottom anchor an empty state
            // would cling to the lower edge, which reads as a layout fault.
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: isRecording ? "waveform" : "mic")
                    .font(.title2)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text(RecordingPresentation.emptyStateText(
                    isRecording: isRecording,
                    hasTranscriptionFailure: model.transcriptionFailure != nil
                ))
                    .font(.body)
                    .foregroundStyle(.secondary)
                if model.transcriptionFailure != nil, isRecording {
                    Text("The audio is being captured either way.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            }
            .padding(.horizontal)
            .frame(maxWidth: .infinity)
        } else {
            transcriptText
        }
    }

    private var transcriptText: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                // Spoken order. Volatile text is visibly lighter, and the
                // caption below never goes away: the live transcript is a
                // catch-up aid, not something to quote from.
                ForEach(model.liveTranscriptRows) { row in
                    Text(row.block.text)
                        .font(Steno.readingBody)
                        .lineSpacing(4)
                        .foregroundStyle(
                            row.kind == .volatile
                                ? AnyShapeStyle(.secondary)
                                : AnyShapeStyle(.primary)
                        )
                }
                if isRecording {
                    Text("Preliminary, corrected after the recording.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: Self.readableWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .textSelection(.enabled)
        }
        // Keeps the newest line in view while the user is at the bottom, and
        // leaves them alone once they scroll up. To verify on device.
        .defaultScrollAnchor(.bottom)
    }

    // MARK: - Notes and controls

    private var footer: some View {
        VStack(spacing: 0) {
            notes
            if !notesFocused {
                controls
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // Left-aligned like the header and the transcript. Centring just this
        // block made it look shifted against everything above it.
        .frame(maxWidth: Self.readableWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .animation(.snappy(duration: 0.2), value: notesFocused)
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Note")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let latestMarker = model.markers.last {
                    StenoStatusPill(
                        durationText(latestMarker),
                        systemImage: "bookmark.fill",
                        tint: Steno.Colors.brand
                    )
                }
                Spacer(minLength: 0)
                if notesFocused {
                    Button("Done") {
                        notesFocused = false
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderless)
                }
            }
            // Open, not behind a button: tapping a small field mid-conversation
            // is already too much motor work.
            TextField("Why this mattered", text: notesBinding, axis: .vertical)
                .lineLimit(1...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Steno.Colors.elevatedSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Steno.Colors.subtleBorder)
                        .allowsHitTesting(false)
                }
                .focused($notesFocused)
                .disabled(!model.canEditAnnotations)
            if let message = RecordingPresentation.annotationMessage(
                hasContent: !model.notes.isEmpty || !model.markers.isEmpty,
                isSaving: model.isSavingAnnotations,
                failure: model.annotationFailure
            ) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(model.annotationFailure == nil ? Color.secondary : Color.red)
            }
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, notesFocused ? 10 : 0)
    }

    private var notesBinding: Binding<String> {
        Binding(get: { model.notes }, set: { model.updateNotes($0) })
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task { await model.mark() }
            } label: {
                Label(markerLabel, systemImage: "bookmark.fill")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 52)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.roundedRectangle(radius: 16))
            .disabled(!isRecording)
            .accessibilityLabel("Add marker")
            .accessibilityHint("Adds a timestamped marker to this recording.")
            .accessibilityIdentifier("recording-add-marker")

            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                let actions = StenoCommandActions(model: app)
                if model.isActive {
                    Task { await actions.stop(in: router) }
                } else {
                    Task { await actions.start() }
                }
            } label: {
                Label(
                    model.isActive ? "Stop" : "Record",
                    systemImage: model.isActive ? "stop.fill" : "record.circle"
                )
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 52)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 16))
            .tint(model.isActive ? .red : Steno.Colors.brand)
            .disabled(model.isActive ? !model.canStop : !app.canStartRecording)
            .accessibilityLabel(Text(
                model.isActive
                    ? RecordingAccessibilityPresentation.stopLabel
                    : RecordingAccessibilityPresentation.recordLabel
            ))
            .accessibilityHint(Text(
                model.isActive
                    ? RecordingAccessibilityPresentation.stopHint
                    : RecordingAccessibilityPresentation.recordHint
            ))
            .accessibilityIdentifier(
                model.isActive ? "recording-stop" : "recording-start"
            )
        }
        .padding()
    }

    private var markerLabel: String {
        model.markers.isEmpty
            ? String(localized: "Mark")
            : String(localized: "Mark (\(model.markers.count))")
    }
}

enum RecordingPresentation {
    static func involuntaryStopText(_ reason: RecordingStopReason) -> String {
        switch reason {
        case .requested:
            String(localized: "Recording ended.")
        case .lowDiskSpace:
            String(localized: "Recording stopped: the device ran out of space. Everything up to that point is saved.")
        case .writerFailure:
            String(localized: "Recording stopped: the audio file could not be written. Everything up to that point is saved.")
        case .ringBufferOverflow:
            String(localized: "Recording stopped: audio arrived faster than it could be written. Everything up to that point is saved.")
        case .diskSpaceMonitoringFailure:
            String(localized: "Recording stopped: free disk space could not be checked for 30 seconds. Everything up to that point is saved.")
        }
    }

    static func emptyStateText(
        isRecording: Bool,
        hasTranscriptionFailure: Bool
    ) -> LocalizedStringResource {
        guard isRecording else { return "Not recording." }
        return hasTranscriptionFailure
            ? "No live transcript on this device."
            : "Listening…"
    }

    static func modelMessage(
        isRecording: Bool,
        transcriptionFailure: String?,
        modelReady: Bool?
    ) -> LocalizedStringResource? {
        if let transcriptionFailure {
            return "Recording. No live transcript: \(transcriptionFailure)"
        }
        guard modelReady == false else { return nil }
        return isRecording
            ? "Recording without transcription. The speech model is not installed."
            : "The speech model is not installed. Recording still works."
    }

    static func annotationMessage(
        hasContent: Bool,
        isSaving: Bool,
        failure: String?
    ) -> LocalizedStringResource? {
        if let failure {
            return "Notes could not be saved: \(failure)"
        }
        guard hasContent, isSaving else { return nil }
        return "Saving notes…"
    }
}
