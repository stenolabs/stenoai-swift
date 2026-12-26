import StenoDomain
import SwiftUI

struct HomeView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .largeTitle) private var greetingSize: CGFloat = 48
    let router: NavigationRouter
    @State private var durations: [MeetingID: TimeInterval] = [:]
    @State private var isStartingRecording = false
    @State private var isCreatingDraft = false
    @State private var recordingStartWasBlocked = false

    var body: some View {
        let recent = Array(app.meetings.sorted { $0.createdAt > $1.createdAt }.prefix(8))
        ScrollView {
            VStack(alignment: .leading, spacing: sizeClass == .regular ? 42 : 32) {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    actions
                }
                library(recent)
            }
            .frame(maxWidth: 720)
            .padding(.horizontal, sizeClass == .regular ? 32 : 20)
            .padding(.top, sizeClass == .regular ? 40 : 20)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Home")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: recent) {
            var loaded: [MeetingID: TimeInterval] = [:]
            for meeting in recent {
                guard !Task.isCancelled else { return }
                if let duration = await app.duration(for: meeting.id), duration.isFinite, duration > 0 {
                    loaded[meeting.id] = duration
                }
            }
            guard !Task.isCancelled else { return }
            durations = loaded
        }
    }

    private var header: some View {
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: 8) {
                Text(context.date, format: .dateTime.weekday(.wide).month(.wide).day())
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(greeting(at: context.date))
                    .font(.system(
                        size: sizeClass == .regular ? greetingSize : greetingSize * 0.8,
                        weight: .semibold,
                        design: .serif
                    ))
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 12) {
            if dynamicTypeSize.isAccessibilitySize {
                stackedActions
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        recordingButton
                        newNoteButton
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    stackedActions
                }
            }

            if recordingStartWasBlocked && !app.recording.isActive {
                Label("The recording couldn’t be started. Try again.", systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(Steno.Colors.error)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if app.isReady {
                Divider()
                transcriptionSetup
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(sizeClass == .regular ? 24 : 16)
        .background {
            RoundedRectangle(cornerRadius: 20)
                .fill(Steno.Colors.brand.opacity(0.08))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(Steno.Colors.brand.opacity(0.18))
                .allowsHitTesting(false)
        }
        .tint(Steno.Colors.brand)
    }

    private var stackedActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            recordingButton
            newNoteButton
        }
    }

    private var transcriptionSetup: some View {
        VStack(alignment: .leading, spacing: 4) {
            if app.language.available.isEmpty {
                if usesAppleTranscription {
                    Text("No Apple transcription languages available")
                        .font(.callout.weight(.semibold))
                }
                Text("You can record microphone audio without choosing a language.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("Transcription language")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(app.language.selectedDisplayName)
                    .font(.callout.weight(.semibold))

                let languageNeedsConfirmation =
                    !app.language.recordingSelection.effectiveLocaleWasChosenExplicitly
                if languageNeedsConfirmation {
                    Text("Language not confirmed")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if needsAppleSpeechModel {
                    Text("Apple speech model not installed")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("You can record microphone audio without the Apple speech model.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if languageNeedsConfirmation {
                    Text("You can record microphone audio without choosing a language.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if showsTranscriptionSetupLink {
                transcriptionSetupButton
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var showsTranscriptionSetupLink: Bool {
        !isStartingRecording && (
            (app.canChangeLanguage && !app.language.available.isEmpty)
                || app.models.isInstalling
                || app.diarizationModels.isInstalling
        )
    }

    private var transcriptionSetupButton: some View {
        Button {
            router.select(.readiness)
        } label: {
            HStack(spacing: 8) {
                Text("Audio readiness")
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(.subheadline.weight(.semibold))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .tint(.primary)
        .accessibilityIdentifier("home-transcription-setup")
    }

    private var usesAppleTranscription: Bool {
        let plan = app.currentTranscriptionPlan()
        return plan.liveProviderID == .apple || plan.finalProviderID == .apple
    }

    private var needsAppleSpeechModel: Bool {
        usesAppleTranscription && app.models.isReady(for: app.language.locale) == false
    }

    private var recordingButton: some View {
        Button {
            if app.recording.isActive {
                router.select(.recording)
            } else {
                requestRecordingStart()
            }
        } label: {
            Group {
                if app.recording.isActive {
                    Label("Open recording", systemImage: "waveform")
                } else if isStartingRecording {
                    HStack(spacing: 8) {
                        ProgressView().accessibilityHidden(true)
                        Text("Starting recording…")
                    }
                } else {
                    Label("Start Recording", systemImage: "record.circle")
                }
            }
            .frame(minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!app.recording.isActive && (!app.canStartRecording || isStartingRecording))
        .accessibilityIdentifier("home-recording")
    }

    private var newNoteButton: some View {
        Button {
            let revision = router.selectionRevision
            isCreatingDraft = true
            Task {
                defer { isCreatingDraft = false }
                let id = await app.createDraftMeeting()
                if let id, router.selectionRevision == revision {
                    router.select(.meeting(id))
                }
            }
        } label: {
            Label("New note", systemImage: "square.and.pencil")
                .frame(minHeight: 44)
        }
        .buttonStyle(.borderless)
        .disabled(!app.isReady || app.libraryActionIsInFlight || isCreatingDraft)
    }

    private func requestRecordingStart() {
        guard !isStartingRecording else { return }
        let revision = router.selectionRevision
        isStartingRecording = true
        recordingStartWasBlocked = false
        Task {
            defer { isStartingRecording = false }
            let accepted = await app.startRecording()
            guard router.selectionRevision == revision else { return }
            if accepted {
                // The recording screen owns capture status and microphone recovery.
                router.select(.recording)
            } else {
                recordingStartWasBlocked = true
            }
        }
    }

    private func library(_ recent: [Meeting]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Recent meetings")
                .font(.system(.title2, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 12)

            Divider()

            if recent.isEmpty {
                Text("Recordings and imports appear here.")
                    .font(Steno.readingBody)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 16)
            }

            ForEach(recent, id: \.id) { meeting in
                meetingRow(meeting)
                Divider()
            }
        }
    }

    private func meetingRow(_ meeting: Meeting) -> some View {
        Button {
            router.select(.meeting(meeting.id))
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(meeting.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    meetingMetadata(meeting)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func meetingMetadata(_ meeting: Meeting) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                date(meeting)
                if let duration = durations[meeting.id] { durationLabel(duration) }
            }
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: 4) {
                date(meeting)
                if let duration = durations[meeting.id] { durationLabel(duration) }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    private func date(_ meeting: Meeting) -> some View {
        Text(meeting.createdAt, format: .dateTime.day().month().year().hour().minute())
    }

    private func durationLabel(_ duration: TimeInterval) -> some View {
        Label(Duration.seconds(duration).formatted(.time(pattern: .hourMinuteSecond)), systemImage: "clock")
            .monospacedDigit()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(RecordingAccessibilityPresentation.durationLabel))
            .accessibilityValue(RecordingAccessibilityPresentation.durationValue(for: duration))
    }

    private func greeting(at date: Date) -> LocalizedStringResource {
        switch Calendar.current.component(.hour, from: date) {
        case 5..<12: "Good morning."
        case 12..<18: "Good afternoon."
        default: "Good evening."
        }
    }
}
