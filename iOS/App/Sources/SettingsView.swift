import SwiftUI

enum SettingsDestination: Hashable, Identifiable {
    case audioReadiness
    case transcriptionModels
    case languageModels
    case demoData

    var id: Self { self }

    init?(sidebarItem: SidebarItem) {
        switch sidebarItem {
        case .readiness:
            self = .audioReadiness
        case .transcriptionModels:
            self = .transcriptionModels
        case .languageModels:
            self = .languageModels
        case .demoData:
            self = .demoData
        default:
            return nil
        }
    }
}

/// Consolidated settings sheet for audio, transcription, language models, and demo data.
struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(TextModelSettings.self) private var textModels
    @Environment(\.dismiss) private var dismiss
    let initialDestination: SettingsDestination?
    @State private var path: [SettingsDestination] = []
    @State private var appliedInitialDestination = false

    init(initialDestination: SettingsDestination? = nil) {
        self.initialDestination = initialDestination
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section("Recording & Transcription") {
                    NavigationLink(value: SettingsDestination.audioReadiness) {
                        LabeledContent {
                            HStack(spacing: 6) {
                                if languageNeedsConfirmation {
                                    Image(systemName: "exclamationmark.circle.fill")
                                        .foregroundStyle(Steno.Colors.uncertain)
                                        .accessibilityHidden(true)
                                }
                                Text(languageSummary)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        } label: {
                            Label("Audio readiness", systemImage: "waveform")
                        }
                    }

                    NavigationLink(value: SettingsDestination.transcriptionModels) {
                        Label("Transcription models", systemImage: "waveform.and.mic")
                    }
                }

                Section("Intelligence") {
                    NavigationLink(value: SettingsDestination.languageModels) {
                        LabeledContent {
                            if let endpoint = textModels.selectedEndpoint {
                                Text(endpoint.name)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        } label: {
                            Label("Language models", systemImage: "brain")
                        }
                    }
                }

                Section("Library") {
                    NavigationLink(value: SettingsDestination.demoData) {
                        Label(
                            DemoDataPresentation.toolTitle,
                            systemImage: SidebarItem.demoData.systemImage
                        )
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: SettingsDestination.self) { destination in
                switch destination {
                case .audioReadiness:
                    AudioReadinessView(session: app.audioSession)
                case .transcriptionModels:
                    TranscriptionModelSettingsView()
                case .languageModels:
                    TextModelSettingsView()
                case .demoData:
                    DemoDataSettingsView()
                }
            }
        }
        .onAppear {
            guard !appliedInitialDestination, let initialDestination else { return }
            appliedInitialDestination = true
            path = [initialDestination]
        }
    }

    private var languageNeedsConfirmation: Bool {
        !app.language.available.isEmpty
            && !app.language.recordingSelection.effectiveLocaleWasChosenExplicitly
    }

    private var languageSummary: String {
        if app.language.available.isEmpty {
            return ""
        }
        return app.language.selectedDisplayName
    }
}
