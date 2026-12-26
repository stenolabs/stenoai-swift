import Observation
import StenoDomain
import StenoLibrary
import StenoPipeline
import SwiftUI

/// Rendering has no lifecycle effects; the meeting detail owns the state lifetime.
struct MeetingAudioPlaybackSection: View {
    @Environment(AppModel.self) private var app
    @Bindable var state: MeetingAudioPlaybackState

    private var isCurrentSource: Bool { state.isCurrentSource(app: app) }
    private var duration: TimeInterval { state.duration(app: app) }
    private var position: TimeInterval { state.position(app: app) }

    var body: some View {
        Group {
            if !state.sources.isEmpty || state.loadError != nil || state.isLoading {
                Section("Original recording") {
                    if state.sources.count > 1 {
                        Picker("Recording", selection: Binding(get: { state.selectedID }, set: { state.select($0, app: app) })) {
                            Text("Choose recording").tag(nil as MediaAssetID?)
                            ForEach(Array(state.sources.enumerated()), id: \.element.id) { index, source in
                                Text("\(title(for: source.asset.kind)) \(index + 1)")
                                    .tag(Optional(source.id))
                            }
                        }
                    }
                    if let selectedSource = state.selectedSource {
                        controls(for: selectedSource)
                    } else if state.isLoading {
                        ProgressView()
                    }
                    if let error = state.loadError ?? app.audioPlayback.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if state.loadError != nil {
                        Button("Reload audio") {
                            let request = state.generation
                            Task { await state.reload(app: app, request: request) }
                        }
                    }
                    if app.recording.isActive, !state.sources.isEmpty {
                        Text("Playback is unavailable during a recording.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func controls(for source: MeetingAudioSource) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Button {
                    let request = state.generation
                    Task { await state.toggle(source, app: app, request: request) }
                } label: {
                    Label(
                        isCurrentSource && app.audioPlayback.isPlaying
                            ? String(localized: "Pause") : String(localized: "Play"),
                        systemImage: isCurrentSource && app.audioPlayback.isPlaying
                            ? "pause.fill" : "play.fill"
                    )
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("meeting-audio-play-pause")
                .disabled(app.recording.isActive || app.audioPlayback.isBusy
                    || app.libraryActionIsInFlight)

                Slider(
                    value: Binding(get: { position }, set: { app.audioPlayback.seek(to: $0) }),
                    in: 0...max(1, duration)
                )
                .disabled(!isCurrentSource || app.recording.isActive || app.audioPlayback.isBusy)
                .accessibilityLabel("Playback position")
                .accessibilityValue(
                    RecordingAccessibilityPresentation.durationValue(for: position, locale: .current)
                )
                .accessibilityIdentifier("meeting-audio-position")
            }
            HStack {
                Text(durationText(position))
                Spacer()
                Text(durationText(duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Playback duration")
            .accessibilityValue(
                RecordingAccessibilityPresentation.durationValue(for: duration, locale: .current)
            )
        }
        .accessibilityIdentifier("meeting-audio-player")
    }

    private func title(for kind: MediaAsset.Kind) -> String {
        switch kind {
        case .micTrack: String(localized: "Microphone")
        case .systemTrack: String(localized: "System audio")
        case .imported: String(localized: "Imported audio")
        }
    }

}

/// Persistent floating Liquid Glass audio player anchored at the bottom of
/// `MeetingDetailView` so playback stays reachable while reading or reviewing.
struct MeetingAudioPlaybackBar: View {
    @Environment(AppModel.self) private var app
    @Bindable var state: MeetingAudioPlaybackState

    private var isCurrentSource: Bool { state.isCurrentSource(app: app) }
    private var duration: TimeInterval { state.duration(app: app) }
    private var position: TimeInterval { state.position(app: app) }
    private var isPlaying: Bool { isCurrentSource && app.audioPlayback.isPlaying }

    var body: some View {
        if !state.sources.isEmpty || state.loadError != nil || state.isLoading {
            VStack(spacing: 8) {
                if let error = state.loadError ?? app.audioPlayback.errorMessage {
                    HStack(spacing: 8) {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                        if state.loadError != nil {
                            Button("Reload audio") {
                                let request = state.generation
                                Task { await state.reload(app: app, request: request) }
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                        }
                    }
                }
                if state.isLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Original recording")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                } else if state.loadError == nil,
                          let selectedSource = state.selectedSource ?? state.sources.first {
                    playerControls(for: selectedSource)
                }

                if app.recording.isActive, !state.sources.isEmpty {
                    Text("Playback is unavailable during a recording.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .stenoGlassCard(cornerRadius: Steno.Metrics.pillRadius)
            .shadow(color: Color.black.opacity(0.08), radius: 12, y: 4)
            .frame(maxWidth: Steno.Metrics.readableWidth)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .accessibilityIdentifier("meeting-audio-player")
        }
    }

    private func playerControls(for source: MeetingAudioSource) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    let request = state.generation
                    Task {
                        guard state.generation == request else { return }
                        state.select(source.id, app: app)
                        await state.toggle(source, app: app, request: state.generation)
                    }
                } label: {
                    Label(
                        isPlaying ? String(localized: "Pause") : String(localized: "Play"),
                        systemImage: isPlaying ? "pause.fill" : "play.fill"
                    )
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.semibold))
                    .frame(width: 40, height: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .tint(Steno.Colors.brand)
                .accessibilityIdentifier("meeting-audio-play-pause")
                .disabled(app.recording.isActive || app.audioPlayback.isBusy || app.libraryActionIsInFlight)

                Button {
                    app.audioPlayback.skip(by: -15)
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.subheadline.weight(.medium))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .disabled(!isCurrentSource || app.recording.isActive || app.audioPlayback.isBusy)
                .accessibilityLabel("Skip back 15 seconds")

                Button {
                    app.audioPlayback.skip(by: 15)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.subheadline.weight(.medium))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .disabled(!isCurrentSource || app.recording.isActive || app.audioPlayback.isBusy)
                .accessibilityLabel("Skip forward 15 seconds")

                Slider(
                    value: Binding(get: { position }, set: { app.audioPlayback.seek(to: $0) }),
                    in: 0...max(1, duration)
                )
                .tint(Steno.Colors.brand)
                .disabled(!isCurrentSource || app.recording.isActive || app.audioPlayback.isBusy)
                .accessibilityLabel("Playback position")
                .accessibilityValue(
                    RecordingAccessibilityPresentation.durationValue(for: position, locale: .current)
                )
                .accessibilityIdentifier("meeting-audio-position")

                Button {
                    app.audioPlayback.cyclePlaybackRate()
                } label: {
                    Text(formattedRate(app.audioPlayback.playbackRate))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Steno.Colors.brand.opacity(0.12), in: Capsule())
                        .foregroundStyle(Steno.Colors.brand)
                }
                .buttonStyle(.plain)
                .disabled(app.recording.isActive)
                .accessibilityLabel("Playback speed")
                .accessibilityValue(formattedRate(app.audioPlayback.playbackRate))
            }

            HStack(spacing: 8) {
                Text(durationText(position))
                Spacer()
                if state.sources.count > 1 {
                    Menu {
                        ForEach(Array(state.sources.enumerated()), id: \.element.id) { index, item in
                            Button {
                                state.select(item.id, app: app)
                            } label: {
                                if state.selectedID == item.id {
                                    Label("\(title(for: item.asset.kind)) \(index + 1)", systemImage: "checkmark")
                                } else {
                                    Text("\(title(for: item.asset.kind)) \(index + 1)")
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(sourceLabel(for: source))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                        }
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                Text(durationText(duration))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private func formattedRate(_ rate: Float) -> String {
        if abs(rate - Float(Int(rate))) < 0.01 {
            return "\(Int(rate))×"
        }
        return rate.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    private func sourceLabel(for source: MeetingAudioSource) -> String {
        if let index = state.sources.firstIndex(where: { $0.id == source.id }) {
            return "\(title(for: source.asset.kind)) \(index + 1)"
        }
        return title(for: source.asset.kind)
    }

    private func title(for kind: MediaAsset.Kind) -> String {
        switch kind {
        case .micTrack: String(localized: "Microphone")
        case .systemTrack: String(localized: "System audio")
        case .imported: String(localized: "Imported audio")
        }
    }
}

@MainActor
@Observable
final class MeetingAudioPlaybackState {
    private(set) var sources: [MeetingAudioSource] = []
    private var sourceURLs: [MediaAssetID: URL] = [:]
    /// Where each track begins in meeting time, see `AppendedTimeline`.
    private var offsets: [MediaAssetID: TimeInterval] = [:]
    private(set) var selectedID: MediaAssetID?
    private(set) var loadError: String?
    private(set) var isLoading = false
    private(set) var generation: UInt64 = 0
    private var meetingID: MeetingID?
    private let loader: @MainActor (Library, MeetingID) async throws -> [MeetingAudioSource]

    init(loader: @escaping @MainActor (Library, MeetingID) async throws -> [MeetingAudioSource] = {
        try await MeetingAudioSource.load(in: $0, meetingID: $1)
    }) {
        self.loader = loader
    }

    var selectedSource: MeetingAudioSource? { sources.first { $0.id == selectedID } }

    func isCurrentSource(app: AppModel) -> Bool {
        guard let selectedID, let url = sourceURLs[selectedID] else { return false }
        return app.audioPlayback.sourceURL == url
    }

    func duration(app: AppModel) -> TimeInterval {
        if isCurrentSource(app: app) { return app.audioPlayback.duration }
        let value = selectedSource?.asset.duration ?? 0
        return value.isFinite ? max(0, value) : 0
    }

    func position(app: AppModel) -> TimeInterval {
        let value = isCurrentSource(app: app) ? app.audioPlayback.currentTime : 0
        return value.isFinite ? min(max(0, value), duration(app: app)) : 0
    }

    /// The playback position in the time the transcript uses.
    func meetingTime(app: AppModel) -> TimeInterval {
        app.audioPlayback.currentTime + (selectedID.flatMap { offsets[$0] } ?? 0)
    }

    /// The track that contains `time`, preferably the selected one.
    func source(at time: TimeInterval) -> MeetingAudioSource? {
        let contains = { (source: MeetingAudioSource) in
            let start = self.offset(of: source)
            return start <= time && time < start + source.asset.duration
        }
        if let selectedSource, contains(selectedSource) { return selectedSource }
        return sources.first(where: contains) ?? selectedSource ?? sources.first
    }

    func offset(of source: MeetingAudioSource) -> TimeInterval {
        offsets[source.id] ?? 0
    }

    func select(_ id: MediaAssetID?, app: AppModel) {
        guard selectedID != id else { return }
        generation &+= 1
        stopCurrentSource(app: app)
        selectedID = id
        app.audioPlayback.clearError()
    }

    func leave(app: AppModel) {
        generation &+= 1
        stopCurrentSource(app: app)
        app.audioPlayback.clearError()
        meetingID = nil
        sources = []
        sourceURLs = [:]
        offsets = [:]
        selectedID = nil
        loadError = nil
        isLoading = false
    }

    func reload(app: AppModel, request: UInt64) async {
        guard generation == request, let meetingID else { return }
        await load(app: app, meetingID: meetingID)
    }

    func load(app: AppModel, meetingID: MeetingID) async {
        leave(app: app)
        self.meetingID = meetingID
        let request = generation
        guard let snapshot = app.runtimeSnapshot() else { return }
        isLoading = true
        defer { if generation == request { isLoading = false } }
        do {
            let loaded = try await loader(snapshot.runtime.library, meetingID)
            guard !Task.isCancelled, generation == request,
                  app.runtime?.library === snapshot.runtime.library else { return }
            let urls = try Dictionary(uniqueKeysWithValues: loaded.map {
                ($0.id, try $0.validatedURL())
            })
            sourceURLs = urls
            offsets = AppendedTimeline.offsets(for: loaded.map(\.asset))
            // Continued recordings in the order they were made.
            sources = loaded.enumerated().sorted {
                (offset(of: $0.element), $0.offset) < (offset(of: $1.element), $1.offset)
            }.map(\.element)
            if loaded.count == 1 { selectedID = loaded[0].id }
        } catch {
            guard !Task.isCancelled, generation == request,
                  app.runtime?.library === snapshot.runtime.library else { return }
            loadError = String(localized: "The saved audio could not be opened.")
        }
    }

    func toggle(_ source: MeetingAudioSource, app: AppModel, request: UInt64) async {
        guard generation == request, !Task.isCancelled,
              selectedID == source.id, !app.recording.isActive,
              !app.libraryActionIsInFlight else { return }
        do {
            let url = try source.validatedURL()
            sourceURLs[source.id] = url
            loadError = nil
            await app.audioPlayback.togglePlayback(url: url)
        } catch {
            stopCurrentSource(app: app)
            loadError = String(localized: "The saved audio could not be opened.")
        }
    }

    func seekAndPlay(to time: TimeInterval, app: AppModel) async {
        guard !app.recording.isActive, !app.libraryActionIsInFlight else { return }
        guard let source = source(at: time) else { return }
        select(source.id, app: app)
        let request = generation
        do {
            let url = try source.validatedURL()
            guard generation == request, !Task.isCancelled else { return }
            sourceURLs[source.id] = url
            loadError = nil
            await app.audioPlayback.play(url: url, at: max(0, time - offset(of: source)))
        } catch {
            stopCurrentSource(app: app)
            loadError = String(localized: "The saved audio could not be opened.")
        }
    }

    private func stopCurrentSource(app: AppModel) {
        if let url = app.audioPlayback.sourceURL, sourceURLs.values.contains(url) {
            app.audioPlayback.stop()
        }
    }
}
