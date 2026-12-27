import Foundation
import StenoDomain
import StenoIntelligence
import StenoPipeline
import SwiftUI
import UIKit

struct MeetingReportsSection: View {
    @Environment(AppModel.self) private var app
    @Environment(TextModelSettings.self) private var textModels
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let meetingID: MeetingID
    let review: MeetingReviewData?
    let transcriptRevisionID: RevisionID?
    /// Whether the transcript or its speakers are still being worked on.
    let isProcessing: Bool
    /// Tracks this recording never got. Copied and shared minutes have to carry
    /// that warning; the label on screen does not travel with the text.
    var unrecordedTracks: [MediaAsset.Kind] = []
    let isCurrentMeeting: () -> Bool
    let showLanguageModels: () -> Void
    @Binding var preferences: MeetingReportPreferences

    @State private var presentation = MeetingReportsPresentation()
    @State private var preflight: TemplateRenderPreflight?
    @State private var loadedPreflightKey: MeetingReportGenerationRequest.Source?
    @State private var preflightLoadGeneration: UInt64 = 0
    @State private var preflightError: String?
    @State private var informationMessage: String?
    @State private var identity = ViewIdentityGeneration<MeetingID>()
    @State private var shareDisclosure = ReportShareDisclosureState()
    @State private var externalConfirmation: ExternalConfirmation?
    @State private var showsGenerationOptions = false
    @State private var catalog = TemplateCatalogStore().load()

    private static let readableWidth: CGFloat = 720

    private enum GenerationTrigger {
        case options
        case retry
    }

    private struct ExternalConfirmation {
        let trigger: GenerationTrigger
        let request: MeetingReportGenerationRequest
        let modelID: String
        let notice: LocalizedExternalModelNotice
    }

    var body: some View {
        Section("Summary") {
            if hasCurrentIdentity {
                reportRows
            } else {
                ProgressView("Loading summary…")
            }
        }
        .task(id: meetingID) {
            let token = identity.begin(meetingID)
            presentation = MeetingReportsPresentation(selectedRunID: preferences.selectedRunID)
            preflight = nil
            loadedPreflightKey = nil
            preflightError = nil
            informationMessage = nil
            externalConfirmation = nil
            showsGenerationOptions = false
            shareDisclosure.discardRequests(notMatching: meetingID)
            await refresh(token)
        }
        .task(id: preflightKey) {
            await loadPreflight()
        }
        // A new transcript and the end of processing change what minutes
        // are made from, and may have started automatic ones.
        .onChange(of: transcriptRevisionID) { retryInitialLoad() }
        .onChange(of: isProcessing) {
            if !isProcessing { retryInitialLoad() }
        }
        .onChange(of: app.minutesRetryCount) { retryInitialLoad() }
        // The default may change in the settings or in another window.
        .onReceive(
            NotificationCenter.default
                .publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)
        ) { _ in
            let stored = TemplateCatalogStore().load()
            if stored != catalog { catalog = stored }
        }
        .task(id: ReportPollingKey(
            meetingID: meetingID,
            pendingJobID: presentation.pendingJobID
        )) {
            guard let token = identity.token(for: meetingID),
                  presentation.pendingJobID != nil
            else { return }
            await refreshLoop(token)
        }
        .alert(
            Text(ReportShareDisclosurePresentation.title),
            isPresented: shareDisclosureIsPresented,
            presenting: shareDisclosure.pendingPayload
        ) { _ in
            Button {
                shareDisclosure.proceed(
                    meetingID: meetingID,
                    store: ReportShareDisclosureStore()
                )
            } label: {
                Text(ReportShareDisclosurePresentation.proceedLabel)
            }
            Button(role: .cancel) {
                shareDisclosure.cancelDisclosure()
            } label: {
                Text(ReportShareDisclosurePresentation.cancelLabel)
            }
        } message: { _ in
            Text(ReportShareDisclosurePresentation.message)
        }
        .sheet(isPresented: reportShareSheetIsPresented) {
            if let request = shareDisclosure.activeRequest,
               request.meetingID == meetingID {
                ReportShareSheet(text: request.payload.text) {
                    shareDisclosure.finishSharing()
                }
            }
        }
    }

    @ViewBuilder
    private var reportRows: some View {
        if let report = presentation.shownReport {
            reportContent(report)
            if !presentation.isPending {
                DisclosureGroup(isExpanded: $showsGenerationOptions) {
                    generationOptions
                        .padding(.top, Steno.Space.s)
                } label: {
                    Text("Create another report")
                        .accessibilityIdentifier("meeting-report-generation-options")
                }
                .frame(maxWidth: Self.readableWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        } else {
            if !presentation.isPending {
                Text("No summary yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            reportActivity
            if presentation.isPending {
                Text("You can leave this meeting and return later.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                generationOptions
            }
        }
    }

    @ViewBuilder
    private var reportActivity: some View {
        if let errorMessage = presentation.errorMessage {
            HStack(alignment: .firstTextBaseline, spacing: Steno.Space.s) {
                reportMessage(
                    errorMessage,
                    systemImage: "exclamationmark.circle",
                    color: Steno.Colors.error
                )
                Spacer(minLength: Steno.Space.s)
                if !presentation.isPending,
                   presentation.hasSnapshotFailure
                    || (presentation.shownReport != nil && currentPreflightError != nil)
                {
                    Button("Try again", action: retryInitialLoad)
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("meeting-report-retry-load")
                } else if presentation.shownReport != nil, canRequestGeneration {
                    generationButton(trigger: .retry) {
                        Text(format.generationTitle)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("meeting-report-retry-generation")
                }
            }
        }

        if presentation.isPending {
            VStack(alignment: .leading, spacing: Steno.Space.xs) {
                HStack(spacing: Steno.Space.s) {
                    ProgressView()
                        .accessibilityHidden(true)
                    Text((pendingFormat ?? format).progressTitle)
                        .font(.callout)
                        .accessibilityIdentifier("meeting-report-generation-progress")
                    Spacer(minLength: Steno.Space.s)
                    if presentation.pendingJobID != nil {
                        Button("Cancel", role: .cancel, action: cancel)
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("meeting-report-cancel-generation")
                    }
                }
                if presentation.pendingJobID != nil {
                    Text(endpointDisplay.modelLabel)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let informationMessage {
                    reportMessage(
                        informationMessage,
                        systemImage: "info.circle",
                        color: Color(uiColor: .secondaryLabel)
                    )
                }
            }
        }
    }

    private var generationOptions: some View {
        VStack(alignment: .leading, spacing: Steno.Space.s) {
            templatePicker
            if !needsAPIConnection {
                modelPicker
            }

            if let message = blockingMessage {
                reportMessage(
                    message,
                    systemImage: "info.circle",
                    color: Color(uiColor: .secondaryLabel)
                )
                if hasTranscript, currentPreflightError != nil, shouldShowPreflightRetry {
                    Button("Try again", action: retryInitialLoad)
                        .buttonStyle(.borderless)
                }
            }

            if let externalNoticeError {
                reportMessage(
                    externalNoticeError,
                    systemImage: "exclamationmark.triangle",
                    color: Steno.Colors.error
                )
            }

            if needsAPIConnection {
                configureAPIButton
                    .buttonStyle(.borderedProminent)
            } else {
                if let speakerHint = viewState.speakerHint {
                    reportMessage(
                        String(localized: speakerHint),
                        systemImage: "person.crop.circle.badge.questionmark",
                        color: Color(uiColor: .secondaryLabel)
                    )
                }
                generationButton(trigger: .options) {
                    Label(viewState.actionTitle, systemImage: "doc.badge.gearshape")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canRequestGeneration)
                .accessibilityIdentifier("meeting-report-generate")
                configureAPIButton
                    .buttonStyle(.borderless)
            }
        }
    }

    private var configureAPIButton: some View {
        Button("Configure API connection", systemImage: "network", action: showLanguageModels)
            .accessibilityIdentifier("meeting-configure-api")
    }

    private var needsAPIConnection: Bool {
        guard hasTranscript, textModels.endpoints.isEmpty else { return false }
        return !MeetingReportsAvailabilityPresentation(appleAvailability).canGenerate
    }

    private var canRequestGeneration: Bool {
        viewState.canGenerate
            && presentation.canBeginGeneration
            && currentPreflight != nil
            && externalNoticeError == nil
    }

    private var hasCurrentIdentity: Bool {
        identity.token(for: meetingID) != nil
    }

    private var hasTranscript: Bool {
        transcriptRevisionID != nil
    }

    private var preflightKey: MeetingReportGenerationRequest.Source? {
        guard let token = identity.token(for: meetingID),
              let revisionID = transcriptRevisionID,
              let generation = app.runtimeSnapshot()?.generation
        else { return nil }
        return MeetingReportGenerationRequest.Source(
            token: token,
            revisionID: revisionID,
            runtimeGeneration: generation
        )
    }

    private var currentPreflight: TemplateRenderPreflight? {
        guard let preflightKey, preflightKey == loadedPreflightKey else { return nil }
        return preflight
    }

    private var currentPreflightError: String? {
        guard let preflightKey, preflightKey == loadedPreflightKey else { return nil }
        return preflightError
    }

    private func generationButton<Label: View>(
        trigger: GenerationTrigger,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button {
            requestGeneration(trigger: trigger)
        } label: {
            label()
        }
        .alert(
            "External model",
            isPresented: externalConfirmationIsPresented(for: trigger),
            presenting: externalConfirmation(for: trigger)
        ) { confirmation in
            Button("Cancel", role: .cancel) {}
            Button("Send and generate") {
                generate(confirmation.request)
            }
        } message: { confirmation in
            Text(
                confirmation.notice.text + "\n\n"
                    + String(localized: "Model: \(confirmation.modelID)") + "\n"
                    + String(localized: "Template") + " · " + confirmation.request.format.title
            )
        }
    }

    private func externalConfirmation(for trigger: GenerationTrigger) -> ExternalConfirmation? {
        guard let externalConfirmation, externalConfirmation.trigger == trigger else { return nil }
        return externalConfirmation
    }

    private func externalConfirmationIsPresented(for trigger: GenerationTrigger) -> Binding<Bool> {
        Binding(
            get: { externalConfirmation(for: trigger) != nil },
            set: { isPresented in
                if !isPresented, externalConfirmation(for: trigger) != nil {
                    externalConfirmation = nil
                }
            }
        )
    }

    private var shouldShowPreflightRetry: Bool {
        presentation.errorMessage == nil
            || (presentation.hasReconciledSnapshot && presentation.shownReport == nil)
    }

    private var modelPicker: some View {
        Picker("Language model", selection: selectedEndpointID) {
            Text("Apple Intelligence (on device)").tag(UUID?.none)
            if let unavailableSelection {
                Text(unavailableSelection.name).tag(Optional(unavailableSelection.id))
                    .disabled(true)
            }
            ForEach(textModels.endpoints, id: \.id) { endpoint in
                Text("\(endpoint.name) (\(endpoint.hosting.displayName))")
                    .tag(Optional(endpoint.id))
            }
        }
        .accessibilityIdentifier("meeting-report-model")
    }

    private var pendingFormat: MeetingReportFormat? {
        MeetingReportFormat(templateID: presentation.pendingTemplateID)
    }

    private var templatePicker: some View {
        Picker("Template", selection: selectedFormat) {
            ForEach(ReportTemplateChoice.all(in: catalog), id: \.id) { template in
                Text(verbatim: ReportTemplatePresentation.name(template))
                    .tag(MeetingReportFormat(templateID: template.id))
            }
        }
        .accessibilityIdentifier("meeting-report-format")
    }

    /// The user's pick while it still exists, otherwise the default.
    private var format: MeetingReportFormat {
        if let picked = preferences.format,
           ReportTemplateChoice.all(in: catalog).contains(where: { $0.id == picked.templateID }) {
            return picked
        }
        return MeetingReportFormat(
            templateID: ReportTemplateChoice.defaultID(
                in: catalog,
                pinned: app.meetings.first { $0.id == meetingID }?
                    .metadata?.pinnedTemplateID
            )
        )
    }

    private var selectedFormat: Binding<MeetingReportFormat> {
        Binding(get: { format }, set: { preferences.format = $0 })
    }

    private var selectedEndpointID: Binding<UUID?> {
        Binding(
            get: { preferences.endpoint?.id },
            set: { endpointID in
                preferences.endpoint = endpointID.flatMap { selectedID in
                    textModels.endpoints.first { $0.id == selectedID }?.snapshot
                }
                // Chat, meeting briefs and the next meeting use it as well.
                textModels.selectedEndpointID = endpointID
            }
        )
    }

    private func reportContent(_ report: StoredTemplateResult) -> some View {
        VStack(alignment: .leading, spacing: Steno.Space.m) {
            VStack(alignment: .leading, spacing: Steno.Space.xs) {
                Text(provenanceLabel(report))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("meeting-report-provenance")

                if presentation.reports.count > 1 {
                    versionMenu
                        .font(.callout)
                }
            }

            reportActivity

            MarkdownLiteView(markdown: report.result.markdown)

            let actionLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Steno.Space.xs))
                : AnyLayout(HStackLayout(spacing: Steno.Space.m))
            actionLayout {
                reportActions(report)
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: Self.readableWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, Steno.Space.xs)
    }

    @ViewBuilder
    private func reportActions(_ report: StoredTemplateResult) -> some View {
        Button {
            UIPasteboard.general.string = MeetingReportsViewState.copyText(
                for: report,
                unrecordedTracks: unrecordedTracks
            )
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
                .labelStyle(.titleAndIcon)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("meeting-report-copy")

        if let payload = MeetingReportsViewState.sharePayload(
            for: report,
            unrecordedTracks: unrecordedTracks
        ) {
            Button {
                shareDisclosure.request(
                    payload,
                    meetingID: meetingID,
                    disclosureSeen: ReportShareDisclosureStore().hasSeenDisclosure
                )
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
                    .labelStyle(.titleAndIcon)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("meeting-report-share")
        }
    }

    private var versionMenu: some View {
        Menu {
            ForEach(presentation.reports, id: \.runID) { report in
                Button {
                    presentation.select(report.runID)
                    preferences.selectedRunID = report.runID
                } label: {
                    if presentation.isShownVersion(report) {
                        Label(versionLabel(report), systemImage: "checkmark")
                    } else {
                        Text(versionLabel(report))
                    }
                }
            }
        } label: {
            Label("Versions", systemImage: "clock.arrow.circlepath")
                .labelStyle(.titleAndIcon)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("meeting-report-versions")
    }

    private var shareDisclosureIsPresented: Binding<Bool> {
        Binding(
            get: { shareDisclosure.isDisclosurePresented(for: meetingID) },
            set: { if !$0 { shareDisclosure.cancelDisclosure() } }
        )
    }

    private var reportShareSheetIsPresented: Binding<Bool> {
        Binding(
            get: { shareDisclosure.isSharePresented(for: meetingID) },
            set: { if !$0 { shareDisclosure.finishSharing() } }
        )
    }

    private func reportMessage(
        _ message: String,
        systemImage: String,
        color: Color
    ) -> some View {
        Label(message, systemImage: systemImage)
            .font(.callout)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var viewState: MeetingReportsViewState {
        MeetingReportsViewState(
            hasReport: presentation.reports.contains {
                $0.result.template.id == format.templateID
            },
            hasTranscript: hasTranscript,
            hasUnconfirmedSpeakers: hasUnconfirmedSpeakers,
            usesExternalEndpoint: endpointDisplay.usesExternalEndpoint,
            appleAvailability: appleAvailability,
            format: format
        )
    }

    private var appleAvailability: TextModelAvailability {
        FoundationModelsProvider().availability
    }

    private var blockingMessage: String? {
        if !hasTranscript {
            return viewState.availabilityMessage.map { String(localized: $0) }
        }
        if let currentPreflightError { return currentPreflightError }
        return viewState.availabilityMessage.map { String(localized: $0) }
    }

    private var hasUnconfirmedSpeakers: Bool {
        review?.clusters.contains { cluster in
            if cluster.containsMultipleSpeakers { return true }
            switch cluster.reviewState {
            case .confirmed:
                return false
            case .unreviewed, .generic, .multiple, .stale:
                return !cluster.isSelf
            }
        } ?? false
    }

    private func externalNotice(
        for endpoint: TextModelEndpointSnapshot,
        preflight: TemplateRenderPreflight
    ) throws -> LocalizedExternalModelNotice {
        try LocalizedExternalModelNotice.make(
            endpoint: TextModelEndpoint(snapshot: endpoint),
            disclosure: preflight.disclosure,
            localDeviceDescription: localDeviceDescription
        )
    }

    private var externalNoticeError: String? {
        if case .unavailableExternal = endpointDisplay {
            return String(localized: "The selected text-model endpoint is no longer available.")
        }
        guard let snapshot = endpointDisplay.endpointSnapshot,
              let preflight = currentPreflight else { return nil }
        do {
            _ = try externalNotice(for: snapshot, preflight: preflight)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var endpointDisplay: ReportTextModelDisplay {
        if presentation.pendingJobID == nil, let unavailableSelection {
            return .unavailableExternal(unavailableSelection.id.uuidString)
        }
        return ReportTextModelDisplay.resolve(
            isPending: presentation.pendingJobID != nil,
            pendingEndpointID: presentation.pendingEndpointID,
            pendingEndpointSnapshot: presentation.pendingEndpointSnapshot,
            pendingNativeGemmaModelSnapshot: presentation.pendingNativeGemmaModelSnapshot,
            selectedEndpointSnapshot: currentEndpointSnapshot,
            configuredEndpoints: textModels.endpoints
        )
    }

    private var currentEndpointSnapshot: TextModelEndpointSnapshot? {
        guard let id = preferences.endpoint?.id else { return nil }
        return textModels.endpoints.first { $0.id == id }?.snapshot
    }

    private var unavailableSelection: TextModelEndpointSnapshot? {
        currentEndpointSnapshot == nil ? preferences.endpoint : nil
    }

    private var localDeviceDescription: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "this iPad" : "this iPhone"
    }

    private func provenanceLabel(_ report: StoredTemplateResult) -> String {
        let date = report.result.createdAt.formatted(
            date: .abbreviated,
            time: .shortened
        )
        let template = ReportTemplatePresentation.name(report.result.template)
        return "\(template) · \(date) · \(MeetingReportsPresentation.engineLabel(report.result.engine))"
    }

    private func versionLabel(_ report: StoredTemplateResult) -> String {
        MeetingReportsPresentation.versionLabel(report)
    }

    private func requestGeneration(trigger: GenerationTrigger) {
        guard isCurrentMeeting(),
              viewState.canGenerate,
              presentation.canBeginGeneration,
              let key = preflightKey,
              let preflight = currentPreflight,
              unavailableSelection == nil else { return }
        let request = MeetingReportGenerationRequest(
            source: key,
            preflight: preflight,
            endpoint: currentEndpointSnapshot,
            format: format
        )
        guard let endpoint = request.endpoint else {
            generate(request)
            return
        }
        do {
            externalConfirmation = ExternalConfirmation(
                trigger: trigger,
                request: request,
                modelID: endpoint.modelID,
                notice: try externalNotice(for: endpoint, preflight: preflight)
            )
        } catch {
            presentation.actionFailed(error.localizedDescription)
        }
    }

    private func generate(_ request: MeetingReportGenerationRequest) {
        guard generationIsCurrent(request) else {
            presentation.actionFailed(staleGenerationMessage)
            return
        }
        guard presentation.beginGeneration() else { return }
        informationMessage = nil
        Task {
            guard generationIsCurrent(request) else {
                presentation.failedToStart(staleGenerationMessage)
                return
            }
            do {
                let job = try await app.requestMeetingMinutes(
                    meetingID: request.source.token.value,
                    textModelEndpointID: request.endpoint?.id.uuidString,
                    textModelEndpointSnapshot: request.endpoint,
                    templateID: request.format.templateID,
                    preflight: request.preflight
                )
                guard identity.accepts(request.source.token, currentValue: meetingID) else {
                    return
                }
                presentation.accepted(job: job)
                preferences.selectedRunID = nil
            } catch {
                guard identity.accepts(request.source.token, currentValue: meetingID) else {
                    return
                }
                presentation.failedToStart(error.localizedDescription)
                await loadPreflight()
            }
        }
    }

    private var staleGenerationMessage: String {
        String(localized: "The report inputs or model destination changed. Please try again.")
    }

    private func generationIsCurrent(_ request: MeetingReportGenerationRequest) -> Bool {
        isCurrentMeeting()
            && preferences.meetingID == meetingID
            && unavailableSelection == nil
            && request.matches(
                source: preflightKey,
                preflight: currentPreflight,
                endpoint: currentEndpointSnapshot,
                format: format
            )
    }

    private func cancel() {
        guard let token = identity.token(for: meetingID),
              let pendingJobID = presentation.pendingJobID
        else { return }
        Task {
            do {
                try await app.cancelReportJob(pendingJobID)
                guard identity.accepts(token, currentValue: meetingID) else {
                    return
                }
                informationMessage = nil
            } catch let error as PipelineError {
                guard identity.accepts(token, currentValue: meetingID) else {
                    return
                }
                switch error {
                case .cancellationTooLate:
                    informationMessage = String(localized: "The summary is almost ready. Steno is waiting for the saved result.")
                default:
                    presentation.actionFailed(error.localizedDescription)
                }
            } catch {
                guard identity.accepts(token, currentValue: meetingID) else {
                    return
                }
                presentation.actionFailed(error.localizedDescription)
            }
            await refresh(token)
        }
    }

    private func retryInitialLoad() {
        guard let token = identity.token(for: meetingID) else { return }
        Task {
            await loadPreflight()
            guard !Task.isCancelled,
                  identity.accepts(token, currentValue: meetingID)
            else { return }
            await refresh(token)
        }
    }

    private func loadPreflight() async {
        guard let key = preflightKey else { return }
        preflightLoadGeneration &+= 1
        let loadGeneration = preflightLoadGeneration
        preflight = nil
        preflightError = nil
        loadedPreflightKey = nil
        do {
            let loaded = try await app.reportPreflight(for: key.token.value)
            guard !Task.isCancelled,
                  preflightKey == key,
                  preflightLoadGeneration == loadGeneration,
                  loaded.meetingID == key.token.value,
                  loaded.revisionID == key.revisionID
            else { return }
            preflight = loaded
            loadedPreflightKey = key
        } catch {
            guard !Task.isCancelled,
                  preflightKey == key,
                  preflightLoadGeneration == loadGeneration
            else { return }
            preflightError = error.localizedDescription
            loadedPreflightKey = key
        }
    }

    private func refreshLoop(
        _ token: ViewIdentityGeneration<MeetingID>.Token
    ) async {
        while !Task.isCancelled {
            await refresh(token)
            guard identity.accepts(token, currentValue: meetingID),
                  presentation.isPending
            else { return }
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
        }
    }

    private func refresh(
        _ token: ViewIdentityGeneration<MeetingID>.Token
    ) async {
        do {
            let snapshot = try await app.reportsSnapshot(for: token.value)
            guard !Task.isCancelled,
                  identity.accepts(token, currentValue: meetingID)
            else { return }
            let previousSelection = presentation.selectedRunID
            presentation.reconcile(reports: snapshot.reports, jobs: snapshot.jobs)
            if preferences.meetingID == meetingID,
               preferences.selectedRunID == previousSelection,
               presentation.selectedRunID != previousSelection {
                // Changed by a new report, not by the user.
                preferences.selectedRunID = nil
            }
            if presentation.consumePreflightRefreshRequest() {
                await loadPreflight()
            }
        } catch {
            guard !Task.isCancelled,
                  identity.accepts(token, currentValue: meetingID)
            else { return }
            presentation.snapshotFailed(error.localizedDescription)
        }
    }
}

private struct ReportPollingKey: Equatable {
    let meetingID: MeetingID
    let pendingJobID: JobID?
}
