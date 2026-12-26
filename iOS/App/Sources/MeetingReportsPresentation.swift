import Foundation
import StenoDomain
import StenoIntelligence
import StenoPipeline

/// What a report is made with: any template, or the short summary.
struct MeetingReportFormat: Hashable {
    static let shortSummary = Self(templateID: Template.basicSummary.id)
    static let fullMinutes = Self(templateID: Template.meetingMinutes.id)

    let templateID: String

    init(templateID: String) {
        self.templateID = templateID
    }

    init?(templateID: String?) {
        guard let templateID else { return nil }
        self.init(templateID: templateID)
    }

    /// The template's name, or its identifier once it no longer exists.
    var title: String {
        TemplateRenderRequest.template(for: templateID)
            .map { ReportTemplatePresentation.name($0) } ?? templateID
    }

    var generationTitle: LocalizedStringResource {
        self == .shortSummary ? "Generate summary" : "Generate minutes"
    }

    var progressTitle: LocalizedStringResource {
        self == .shortSummary ? "Generating summary…" : "Generating minutes…"
    }
}

struct MeetingReportPreferences {
    private(set) var meetingID: MeetingID?
    /// Nil until the user picks one. The default applies until then.
    var format: MeetingReportFormat?
    var endpoint: TextModelEndpointSnapshot?
    /// The version the user picked. Nil shows the latest one.
    var selectedRunID: RunID?

    mutating func selectMeeting(
        _ meetingID: MeetingID,
        defaultEndpoint: TextModelEndpointSnapshot?
    ) {
        guard self.meetingID != meetingID else { return }
        self.meetingID = meetingID
        format = nil
        endpoint = defaultEndpoint
        selectedRunID = nil
    }
}

struct MeetingReportGenerationRequest: Equatable {
    struct Source: Equatable {
        let token: ViewIdentityGeneration<MeetingID>.Token
        let revisionID: RevisionID
        let runtimeGeneration: UInt64
    }

    let source: Source
    let preflight: TemplateRenderPreflight
    let endpoint: TextModelEndpointSnapshot?
    let format: MeetingReportFormat

    init(
        source: Source,
        preflight: TemplateRenderPreflight,
        endpoint: TextModelEndpointSnapshot?,
        format: MeetingReportFormat = .shortSummary
    ) {
        self.source = source
        self.preflight = preflight
        self.endpoint = endpoint
        self.format = format
    }

    func matches(
        source: Source?,
        preflight: TemplateRenderPreflight?,
        endpoint: TextModelEndpointSnapshot?,
        format: MeetingReportFormat = .shortSummary
    ) -> Bool {
        self.source == source
            && self.preflight == preflight
            && self.preflight.meetingID == self.source.token.value
            && self.preflight.revisionID == self.source.revisionID
            && self.endpoint == endpoint
            && self.format == format
    }
}

struct MeetingReportsPresentation: Equatable {
    var reports: [StoredTemplateResult] = []
    var selectedRunID: RunID?
    var pendingJobID: JobID?
    private(set) var pendingEndpointSnapshot: TextModelEndpointSnapshot?
    private(set) var pendingEndpointID: String?
    private(set) var pendingNativeGemmaModelSnapshot: NativeGemmaModelSnapshot?
    private(set) var pendingTemplateID: String?
    var isStarting = false
    var errorMessage: String?
    private(set) var needsPreflightRefresh = false
    private(set) var hasReconciledSnapshot = false
    private var selectionWasManual = false
    private(set) var hasSnapshotFailure = false
    private let failureLedger: TemplateRenderPinsFailureObservationLedger

    init(
        reports: [StoredTemplateResult] = [],
        selectedRunID: RunID? = nil,
        failureLedger: TemplateRenderPinsFailureObservationLedger = .process
    ) {
        self.reports = reports
        self.selectedRunID = selectedRunID
        selectionWasManual = selectedRunID != nil
        self.failureLedger = failureLedger
    }

    var shownReport: StoredTemplateResult? {
        selectedRunID.flatMap { selected in
            reports.first { $0.runID == selected }
        } ?? reports.first
    }

    var isPending: Bool {
        isStarting || pendingJobID != nil
    }

    var canBeginGeneration: Bool {
        hasReconciledSnapshot && !isPending
    }

    mutating func beginGeneration() -> Bool {
        guard canBeginGeneration else { return false }
        isStarting = true
        errorMessage = nil
        needsPreflightRefresh = false
        hasSnapshotFailure = false
        return true
    }

    mutating func accepted(job: Job) {
        isStarting = false
        recordPendingJob(job)
        errorMessage = nil
        needsPreflightRefresh = false
        hasSnapshotFailure = false
        selectionWasManual = false
    }

    mutating func failedToStart(_ message: String) {
        isStarting = false
        clearPendingJob()
        errorMessage = message
        needsPreflightRefresh = false
        hasSnapshotFailure = false
    }

    mutating func snapshotFailed(_ message: String) {
        errorMessage = message
        needsPreflightRefresh = false
        hasSnapshotFailure = true
    }

    mutating func actionFailed(_ message: String) {
        errorMessage = message
        needsPreflightRefresh = false
        hasSnapshotFailure = false
    }

    mutating func reconcile(
        reports newReports: [StoredTemplateResult],
        jobs: [Job]
    ) {
        let isInitialSnapshot = !hasReconciledSnapshot
        hasReconciledSnapshot = true
        // A report that arrived since then answers the failure before it.
        if hasSnapshotFailure
            || (!isInitialSnapshot && newReports.contains { report in
                !reports.contains { $0.runID == report.runID }
            }) {
            errorMessage = nil
            hasSnapshotFailure = false
        }
        reports = newReports
        if let selectedRunID,
           !reports.contains(where: { $0.runID == selectedRunID }) {
            self.selectedRunID = reports.first?.runID
            selectionWasManual = false
        }

        let hadPendingJob = pendingJobID != nil
        adoptActiveJobIfAvailable(in: jobs)
        // What is being made now replaces the failure before it.
        if !hadPendingJob, pendingJobID != nil { errorMessage = nil }

        if isInitialSnapshot,
           pendingJobID == nil,
           let failed = failureLedger.claimLatestFailure(in: jobs) {
            errorMessage = failed.errorMessage
                ?? String(localized: "Generate the summary again to confirm the current inputs.")
            needsPreflightRefresh = true
            hasSnapshotFailure = false
        }

        guard let pendingJobID,
              let pending = jobs.first(where: { $0.id == pendingJobID })
        else {
            return
        }
        recordPendingJob(pending)
        let expectedRunID = PipelineRunIdentity.runID(for: pending)

        switch pending.status {
        case .queued, .running:
            break
        case .finished:
            errorMessage = nil
            needsPreflightRefresh = false
            hasSnapshotFailure = false
            if reports.contains(where: { $0.runID == expectedRunID }) {
                if !selectionWasManual {
                    selectedRunID = expectedRunID
                }
            } else {
                errorMessage = String(localized: "The summary finished without a readable result.")
            }
            clearPendingJob()
        case .failed:
            clearPendingJob()
            errorMessage = pending.errorMessage
                ?? String(localized: "The summary could not be generated.")
            needsPreflightRefresh = pending.failureReason == .templateRenderInputChanged
                || pending.failureReason == .templateRenderPinsRequired
                || pending.failureReason == .textModelEndpointConfigurationIncomplete
            hasSnapshotFailure = false
        case .cancelled:
            clearPendingJob()
            errorMessage = nil
            needsPreflightRefresh = false
            hasSnapshotFailure = false
        }
        adoptActiveJobIfAvailable(in: jobs)
    }

    mutating func select(_ runID: RunID) {
        guard reports.contains(where: { $0.runID == runID }) else { return }
        selectedRunID = runID
        selectionWasManual = true
    }

    mutating func consumePreflightRefreshRequest() -> Bool {
        let requested = needsPreflightRefresh
        needsPreflightRefresh = false
        return requested
    }

    private mutating func adoptActiveJobIfAvailable(in jobs: [Job]) {
        guard pendingJobID == nil,
              let active = jobs.first(where: {
                  $0.kind == .templateRender
                      && ($0.status == .queued || $0.status == .running)
              }) else { return }
        recordPendingJob(active)
        selectionWasManual = false
    }

    private mutating func recordPendingJob(_ job: Job) {
        pendingJobID = job.id
        pendingEndpointSnapshot = job.textModelEndpointSnapshot
        pendingEndpointID = job.textModelEndpointID
        pendingNativeGemmaModelSnapshot = job.nativeGemmaModelSnapshot
        pendingTemplateID = job.templateID
    }

    private mutating func clearPendingJob() {
        pendingJobID = nil
        pendingEndpointSnapshot = nil
        pendingEndpointID = nil
        pendingNativeGemmaModelSnapshot = nil
        pendingTemplateID = nil
    }

    static func engineLabel(
        _ engine: EngineDescriptor,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        let name = DemoDisplayLocalization.engineName(engine.name, locale: locale)
        if let modelVersion = engine.modelVersion {
            return "\(name) · \(modelVersion)"
        }
        return name
    }

    static func versionLabel(
        _ report: StoredTemplateResult,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return "\(ReportTemplatePresentation.name(report.result.template, locale: locale)) · "
            + "\(formatter.string(from: report.result.createdAt)) · "
            + engineLabel(report.result.engine, locale: locale)
    }

    func isShownVersion(_ report: StoredTemplateResult) -> Bool {
        shownReport?.runID == report.runID
    }
}

struct MeetingReportsAvailabilityPresentation: Equatable {
    let canGenerate: Bool
    let message: LocalizedStringResource?

    init(_ availability: TextModelAvailability) {
        switch availability {
        case .available:
            canGenerate = true
            message = nil
        case .unavailable:
            canGenerate = false
            message = Self.message(for: availability)
        }
    }

    private static func message(
        for availability: TextModelAvailability
    ) -> LocalizedStringResource? {
        switch availability {
        case .available:
            nil
        case .unavailable(.deviceNotEligible):
            "This device does not support Apple Intelligence."
        case .unavailable(.appleIntelligenceNotEnabled):
            "Apple Intelligence is not enabled."
        case .unavailable(.modelNotReady):
            "The Apple Intelligence model is not available yet."
        case .unavailable(.unknown):
            "The text model is currently unavailable."
        }
    }
}

struct ReportSharePayload: Equatable {
    let text: String

    init(text: String) {
        self.text = text
    }

    init(report: StoredTemplateResult) {
        text = report.result.markdown
    }
}

struct MeetingReportsViewState: Equatable {
    let actionTitle: LocalizedStringResource
    let canGenerate: Bool
    let availabilityMessage: LocalizedStringResource?
    let speakerHint: LocalizedStringResource?

    init(
        hasReport: Bool,
        hasTranscript: Bool,
        hasUnconfirmedSpeakers: Bool,
        usesExternalEndpoint: Bool,
        appleAvailability: TextModelAvailability,
        format: MeetingReportFormat = .shortSummary
    ) {
        actionTitle = Self.actionTitle(hasReport: hasReport, format: format)
        speakerHint = hasUnconfirmedSpeakers
            ? "Some speakers are still unconfirmed. Generated reports use generic speaker labels until you confirm them."
            : nil

        if !hasTranscript {
            canGenerate = false
            availabilityMessage = "A transcript is required to generate a summary."
        } else if usesExternalEndpoint {
            canGenerate = true
            availabilityMessage = nil
        } else {
            let availability = MeetingReportsAvailabilityPresentation(
                appleAvailability
            )
            canGenerate = availability.canGenerate
            availabilityMessage = availability.message
        }
    }

    static func actionTitle(
        hasReport: Bool,
        format: MeetingReportFormat = .shortSummary
    ) -> LocalizedStringResource {
        hasReport ? "Regenerate" : format.generationTitle
    }

    /// The minutes as text for the clipboard.
    ///
    /// Carries the incompleteness note when a track is missing: the label on
    /// screen does not travel with copied text, and minutes that leave out one
    /// side of a conversation must not read like complete ones.
    static func copyText(
        for report: StoredTemplateResult?,
        unrecordedTracks: [MediaAsset.Kind] = []
    ) -> String? {
        guard let report else { return nil }
        guard let note = MeetingMarkdown.incompleteRecordingNote(
            unrecordedTracks
        ) else {
            return report.result.markdown
        }
        return "\(note)\n\n\(report.result.markdown)"
    }

    static func sharePayload(
        for report: StoredTemplateResult?,
        unrecordedTracks: [MediaAsset.Kind] = []
    ) -> ReportSharePayload? {
        guard let text = copyText(
            for: report,
            unrecordedTracks: unrecordedTracks
        ) else { return nil }
        return ReportSharePayload(text: text)
    }
}
