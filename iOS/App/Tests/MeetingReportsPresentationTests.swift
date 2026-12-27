import Foundation
import StenoDomain
import StenoIntelligence
import StenoPipeline
import Testing
@testable import Steno

@Suite("Meeting reports presentation")
struct MeetingReportsPresentationTests {
    @Test("generation gate is synchronous")
    func generationGateIsSynchronous() {
        var state = MeetingReportsPresentation()
        state.reconcile(reports: [], jobs: [])

        let first = state.beginGeneration()
        let second = state.beginGeneration()

        #expect(first)
        #expect(!second)
        #expect(state.isStarting)
    }

    @Test("generation waits for the first reports and jobs snapshot")
    func generationWaitsForInitialSnapshot() {
        var state = MeetingReportsPresentation()

        #expect(!state.canBeginGeneration)
        let rejected = state.beginGeneration()
        #expect(!rejected)

        state.reconcile(reports: [], jobs: [])

        #expect(state.hasReconciledSnapshot)
        #expect(state.canBeginGeneration)
        let accepted = state.beginGeneration()
        #expect(accepted)
    }

    @Test("a successful retry clears the first snapshot error and unlocks generation")
    func successfulInitialSnapshotRetryUnlocksGeneration() {
        var state = MeetingReportsPresentation()
        state.snapshotFailed("FIRST_SNAPSHOT_FAILED")

        #expect(!state.hasReconciledSnapshot)
        #expect(!state.canBeginGeneration)
        #expect(state.errorMessage == "FIRST_SNAPSHOT_FAILED")

        state.reconcile(reports: [], jobs: [])

        #expect(state.hasReconciledSnapshot)
        #expect(state.canBeginGeneration)
        #expect(state.errorMessage == nil)
    }

    @Test("a successful retry recognizes an existing persistent job")
    func successfulInitialSnapshotRetryRecognizesJob() {
        let old = report("old", at: 1)
        let active = job(status: .running)
        var state = MeetingReportsPresentation()
        state.snapshotFailed("FIRST_SNAPSHOT_FAILED")

        state.reconcile(reports: [old], jobs: [active])

        #expect(state.hasReconciledSnapshot)
        #expect(state.errorMessage == nil)
        #expect(state.pendingJobID == active.id)
        #expect(state.shownReport == old)
        #expect(!state.canBeginGeneration)
    }

    @Test("pending format comes from the persisted job and clears when the job ends")
    func pendingFormatComesFromJob() {
        var active = Job(
            kind: .templateRender,
            meetingID: MeetingID(),
            templateID: Template.meetingMinutes.id,
            status: .running
        )
        var state = MeetingReportsPresentation()
        state.reconcile(reports: [], jobs: [active])
        #expect(MeetingReportFormat(templateID: state.pendingTemplateID) == .fullMinutes)
        #expect(!state.canBeginGeneration)

        active.status = .cancelled
        state.reconcile(reports: [], jobs: [active])
        #expect(state.pendingTemplateID == nil)
        #expect(state.canBeginGeneration)
    }

    @Test("a report that arrives replaces the error of the attempt before it")
    func arrivingReportErasesError() {
        var state = MeetingReportsPresentation()
        state.reconcile(reports: [], jobs: [])
        state.actionFailed("MODEL_FAILED")

        state.reconcile(reports: [report("new", at: 1)], jobs: [])

        #expect(state.errorMessage == nil)
    }

    @Test("a later snapshot does not erase an action error")
    func snapshotDoesNotEraseActionError() {
        var state = MeetingReportsPresentation()
        state.reconcile(reports: [], jobs: [])
        state.actionFailed("CANCEL_FAILED")

        state.reconcile(reports: [], jobs: [])

        #expect(state.errorMessage == "CANCEL_FAILED")
    }

    @Test("an existing job from another endpoint uses the visible reports as its baseline")
    func existingDifferentEndpointJobUsesSnapshotBaseline() {
        let meetingID = MeetingID()
        let old = report("old", at: 1)
        var active = Job(
            kind: .templateRender,
            meetingID: meetingID,
            textModelEndpointID: "endpoint-used-by-persistent-job",
            status: .running
        )
        var state = MeetingReportsPresentation()

        state.reconcile(reports: [old], jobs: [active])

        #expect(state.pendingJobID == active.id)
        #expect(!state.canBeginGeneration)

        active.status = .finished
        let new = report(
            "new",
            at: 2,
            runID: PipelineRunIdentity.runID(for: active)
        )
        state.reconcile(reports: [new, old], jobs: [active])

        #expect(state.shownReport == new)
        #expect(!state.isPending)
    }

    @Test("an existing report stays visible while its replacement runs")
    func existingReportStaysVisible() {
        let old = report("old", at: 1)
        let queued = job(status: .queued)
        var running = queued
        running.status = .running
        var state = MeetingReportsPresentation(reports: [old])

        state.accepted(job: queued)
        state.reconcile(reports: [old], jobs: [running])

        #expect(state.shownReport == old)
        #expect(state.isPending)
    }

    @Test("a completed replacement selects the newest result")
    func completedReplacementSelectsNewest() {
        let old = report("old", at: 1)
        var finished = job(status: .queued)
        let new = report(
            "new",
            at: 2,
            runID: PipelineRunIdentity.runID(for: finished)
        )
        var state = MeetingReportsPresentation(reports: [old])
        state.accepted(job: finished)
        finished.status = .finished

        state.reconcile(reports: [new, old], jobs: [finished])

        #expect(state.shownReport == new)
        #expect(!state.isPending)
    }

    @Test("a result that arrives after its finished job becomes selected")
    func lateCompletedReportBecomesSelected() {
        let old = report("old", at: 1)
        let queued = job(status: .queued)
        let new = report(
            "new",
            at: 2,
            runID: PipelineRunIdentity.runID(for: queued)
        )
        var running = queued
        running.status = .running
        var finished = queued
        finished.status = .finished
        var state = MeetingReportsPresentation(reports: [old])

        state.accepted(job: queued)
        state.reconcile(reports: [old], jobs: [running])

        state.reconcile(reports: [new, old], jobs: [finished])

        #expect(state.shownReport == new)
        #expect(!state.isPending)
    }

    @Test("a newly accepted generation resets an older manual selection")
    func newGenerationResetsManualSelection() {
        let old = report("old", at: 1)
        let queued = job(status: .queued)
        let new = report(
            "new",
            at: 2,
            runID: PipelineRunIdentity.runID(for: queued)
        )
        var finished = queued
        finished.status = .finished
        var state = MeetingReportsPresentation(reports: [old])

        state.select(old.runID)
        state.accepted(job: queued)
        state.reconcile(reports: [new, old], jobs: [finished])

        #expect(state.shownReport == new)
        #expect(!state.isPending)
    }

    @Test("a finished render without a new result stops polling")
    func finishedRenderWithoutNewResultStopsPolling() {
        let old = report("old", at: 1)
        let queued = job(status: .queued)
        var finished = queued
        finished.status = .finished
        var state = MeetingReportsPresentation(reports: [old])

        state.accepted(job: queued)
        #expect(state.isPending)
        state.reconcile(reports: [old], jobs: [finished])
        #expect(!state.isPending)
        #expect(state.errorMessage == String(localized: "The summary finished without a readable result."))
    }

    @Test("failure preserves an explicitly selected older version")
    func failurePreservesSelection() {
        let old = report("old", at: 1)
        let new = report("new", at: 2)
        var failed = job(status: .queued)
        var state = MeetingReportsPresentation(reports: [new, old])
        state.select(old.runID)
        state.accepted(job: failed)
        failed.status = .failed
        failed.errorMessage = "MODEL_FAILED"

        state.reconcile(reports: [new, old], jobs: [failed])

        #expect(state.shownReport == old)
        #expect(state.errorMessage == "MODEL_FAILED")
    }

    @Test("historical failures do not become the current banner")
    func historicalFailuresStayHistorical() {
        var failed = job(status: .failed)
        failed.errorMessage = "OLD_FAILURE"
        var state = MeetingReportsPresentation()

        state.reconcile(reports: [], jobs: [failed])

        #expect(state.errorMessage == nil)
        #expect(!state.isPending)
    }

    @Test("a result persisted before job completion remains pending until that exact job finishes")
    func resultBeforeFinishedRemainsPending() {
        var running = job(status: .running)
        let exact = report(
            "exact",
            at: 2,
            runID: PipelineRunIdentity.runID(for: running)
        )
        var state = MeetingReportsPresentation()

        state.reconcile(reports: [exact], jobs: [running])
        #expect(state.isPending)

        running.status = .finished
        state.reconcile(reports: [exact], jobs: [running])
        #expect(!state.isPending)
        #expect(state.shownReport == exact)
    }

    @Test("a crash-recovered queued job owns its already committed exact result")
    func crashRecoveredJobKeepsExactResultPending() {
        var recovered = Job(
            kind: .templateRender,
            meetingID: MeetingID(),
            textModelEndpointID: UUID().uuidString,
            status: .queued
        )
        let exact = report(
            "committed before crash",
            at: 2,
            runID: PipelineRunIdentity.runID(for: recovered)
        )
        var state = MeetingReportsPresentation()

        state.reconcile(reports: [exact], jobs: [recovered])
        #expect(state.isPending)

        recovered.status = .finished
        state.reconcile(reports: [exact], jobs: [recovered])
        #expect(!state.isPending)
        #expect(state.shownReport == exact)
    }

    @Test("parallel unrelated results cannot satisfy the observed job")
    func parallelResultDoesNotSatisfyObservedJob() {
        var observed = Job(
            kind: .templateRender,
            meetingID: MeetingID(),
            textModelEndpointID: "provider-a",
            status: .running
        )
        let other = Job(
            kind: .templateRender,
            meetingID: observed.meetingID,
            textModelEndpointID: "provider-b",
            status: .finished
        )
        let unrelated = report(
            "other provider",
            at: 3,
            runID: PipelineRunIdentity.runID(for: other)
        )
        var state = MeetingReportsPresentation()

        state.reconcile(reports: [unrelated], jobs: [observed, other])
        observed.status = .finished
        state.reconcile(reports: [unrelated], jobs: [observed, other])

        #expect(!state.isPending)
        #expect(state.errorMessage == String(localized: "The summary finished without a readable result."))
        #expect(state.shownReport == unrelated)
    }

    @Test("a terminal observed job hands polling directly to the next active job")
    func terminalJobAdoptsNextActiveJobInSameSnapshot() {
        var first = job(status: .queued)
        let second = Job(
            kind: .templateRender,
            meetingID: first.meetingID,
            textModelEndpointID: "provider-b",
            status: .running
        )
        let firstResult = report(
            "first",
            at: 1,
            runID: PipelineRunIdentity.runID(for: first)
        )
        var state = MeetingReportsPresentation()
        state.accepted(job: first)
        first.status = .finished

        state.reconcile(reports: [firstResult], jobs: [first, second])

        #expect(state.pendingJobID == second.id)
        #expect(state.isPending)
        #expect(!state.canBeginGeneration)
        #expect(state.shownReport == firstResult)

        var finishedSecond = second
        finishedSecond.status = .finished
        let secondResult = report(
            "second",
            at: 2,
            runID: PipelineRunIdentity.runID(for: second)
        )
        state.reconcile(
            reports: [secondResult, firstResult],
            jobs: [first, finishedSecond]
        )

        #expect(!state.isPending)
        #expect(state.shownReport == secondResult)
    }

    @Test("pending disclosure remains pinned when another scene changes selection")
    func pendingDisclosureUsesJobSnapshot() {
        let pinned = TextModelEndpointSnapshot(
            id: UUID(),
            name: "Pinned host",
            baseURL: URL(string: "https://pinned.example.test/v1")!,
            modelID: "pinned-model",
            requiresAPIKey: true
        )
        let active = Job(
            kind: .templateRender,
            meetingID: MeetingID(),
            textModelEndpointID: pinned.id.uuidString,
            textModelEndpointSnapshot: pinned,
            status: .running
        )
        var state = MeetingReportsPresentation()

        state.reconcile(reports: [], jobs: [active])

        #expect(state.pendingEndpointSnapshot == pinned)
        #expect(state.pendingEndpointID == pinned.id.uuidString)
    }

    @Test("template input failure requests one immediate preflight refresh")
    func inputFailureRequestsPreflightRefresh() {
        var failed = job(status: .failed)
        failed.failureReason = .templateRenderInputChanged
        var state = MeetingReportsPresentation()
        state.accepted(job: failed)

        state.reconcile(reports: [], jobs: [failed])

        let firstRequest = state.consumePreflightRefreshRequest()
        let secondRequest = state.consumePreflightRefreshRequest()
        #expect(firstRequest)
        #expect(!secondRequest)
    }

    @Test("legacy external-job failure requests one immediate preflight refresh")
    func missingPinsFailureRequestsPreflightRefresh() {
        var failed = job(status: .failed)
        failed.failureReason = .templateRenderPinsRequired
        var state = MeetingReportsPresentation()
        state.accepted(job: failed)

        state.reconcile(reports: [], jobs: [failed])

        let firstRequest = state.consumePreflightRefreshRequest()
        let secondRequest = state.consumePreflightRefreshRequest()
        #expect(firstRequest)
        #expect(!secondRequest)
    }

    @Test("an incomplete endpoint configuration requests a preflight refresh")
    func incompleteEndpointConfigurationRequestsPreflightRefresh() {
        var failed = job(status: .failed)
        failed.failureReason = .textModelEndpointConfigurationIncomplete
        var state = MeetingReportsPresentation()
        state.accepted(job: failed)

        state.reconcile(reports: [], jobs: [failed])

        let firstRequest = state.consumePreflightRefreshRequest()
        let secondRequest = state.consumePreflightRefreshRequest()
        #expect(firstRequest)
        #expect(!secondRequest)
    }

    @Test("a cold latest missing-pins failure is actionable and refreshes once")
    func coldMissingPinsFailureIsObservedOnce() {
        let ledger = TemplateRenderPinsFailureObservationLedger()
        var failed = Job(
            kind: .templateRender,
            meetingID: MeetingID(),
            status: .failed,
            createdAt: Date(timeIntervalSince1970: 2),
            errorMessage: "Generate the minutes again to confirm the current inputs.",
            failureReason: .templateRenderPinsRequired
        )
        let older = Job(
            kind: .templateRender,
            meetingID: failed.meetingID,
            status: .failed,
            createdAt: Date(timeIntervalSince1970: 1),
            errorMessage: "OLDER_FAILURE"
        )
        var state = MeetingReportsPresentation(failureLedger: ledger)

        state.reconcile(reports: [], jobs: [older, failed])

        let observedMessage = state.errorMessage
        let couldBeginGeneration = state.canBeginGeneration
        let firstRefresh = state.consumePreflightRefreshRequest()
        let repeatedRefresh = state.consumePreflightRefreshRequest()
        let beganGeneration = state.beginGeneration()
        #expect(observedMessage == failed.errorMessage)
        #expect(firstRefresh)
        #expect(!repeatedRefresh)
        #expect(couldBeginGeneration)
        #expect(beganGeneration)
        #expect(state.errorMessage == nil)

        failed.status = .failed
        var remounted = MeetingReportsPresentation(failureLedger: ledger)
        remounted.reconcile(reports: [], jobs: [older, failed])
        let remountedRefresh = remounted.consumePreflightRefreshRequest()
        #expect(remounted.errorMessage == nil)
        #expect(!remountedRefresh)
    }

    @Test("a newer terminal job suppresses an older cold missing-pins failure")
    func onlyLatestTemplateFailureIsRelevantOnColdOpen() {
        let meetingID = MeetingID()
        let failed = Job(
            kind: .templateRender,
            meetingID: meetingID,
            status: .failed,
            createdAt: Date(timeIntervalSince1970: 1),
            errorMessage: "OLD_PINS_FAILURE",
            failureReason: .templateRenderPinsRequired
        )
        let newer = Job(
            kind: .templateRender,
            meetingID: meetingID,
            status: .finished,
            createdAt: Date(timeIntervalSince1970: 2)
        )
        var state = MeetingReportsPresentation(
            failureLedger: TemplateRenderPinsFailureObservationLedger()
        )

        state.reconcile(reports: [], jobs: [failed, newer])

        let requestedRefresh = state.consumePreflightRefreshRequest()
        #expect(state.errorMessage == nil)
        #expect(!requestedRefresh)
        #expect(state.canBeginGeneration)
    }

    @Test("deleted selection falls back and cancellation keeps the report")
    func deletionAndCancellationKeepTruthfulSelection() {
        let old = report("old", at: 1)
        let new = report("new", at: 2)
        var cancelled = job(status: .queued)
        var state = MeetingReportsPresentation(reports: [new, old])
        state.select(old.runID)
        state.accepted(job: cancelled)
        cancelled.status = .cancelled

        state.reconcile(reports: [new], jobs: [cancelled])

        #expect(state.shownReport == new)
        #expect(state.errorMessage == nil)
        #expect(!state.isPending)
    }

    @Test("engine and share labels describe the selected immutable result")
    func engineAndShareLabels() {
        let stored = report("SHARE_SENTINEL", at: 1, modelVersion: "gemma-3")

        #expect(MeetingReportsPresentation.engineLabel(stored.result.engine)
            == "fixture · gemma-3")
        #expect(
            MeetingReportsPresentation.engineLabel(
                EngineDescriptor(name: "Synthetic Demo", version: "1"),
                locale: Locale(identifier: "de")
            ) == "Synthetische Demo"
        )
        #expect(ReportSharePayload(report: stored).text == "SHARE_SENTINEL")
    }

    @Test("first report share explains the exact data boundary")
    func reportShareDisclosureCopy() {
        let message = ReportShareDisclosurePresentation.message.key

        #expect(message.contains("selected report text"))
        #expect(message.contains("chosen app or service"))
        #expect(message.contains("Audio"))
        #expect(message.contains("voice evidence"))
        #expect(message.contains("embeddings"))
        #expect(message.contains("not included"))
    }

    @Test("cancelling first-share disclosure does not persist consent")
    func cancellingShareDisclosureDoesNotMarkItSeen() throws {
        let suite = "ReportShareDisclosureTests.cancel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ReportShareDisclosureStore(defaults: defaults)
        let payload = ReportSharePayload(text: "SHARE_SENTINEL")
        let meetingID = MeetingID()
        var state = ReportShareDisclosureState()

        state.request(
            payload,
            meetingID: meetingID,
            disclosureSeen: store.hasSeenDisclosure
        )
        state.cancelDisclosure()

        #expect(!store.hasSeenDisclosure)
        #expect(state.pendingPayload == nil)
        #expect(state.activePayload == nil)
        #expect(!state.isDisclosurePresented(for: meetingID))
        #expect(!state.isSharePresented(for: meetingID))
    }

    @Test("proceeding to the share sheet persists disclosure and later shares directly")
    func proceedingPersistsShareDisclosure() throws {
        let suite = "ReportShareDisclosureTests.proceed.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ReportShareDisclosureStore(defaults: defaults)
        let payload = ReportSharePayload(text: "SHARE_SENTINEL")
        let meetingID = MeetingID()
        var first = ReportShareDisclosureState()

        first.request(
            payload,
            meetingID: meetingID,
            disclosureSeen: store.hasSeenDisclosure
        )
        #expect(first.isDisclosurePresented(for: meetingID))
        #expect(!first.isSharePresented(for: meetingID))
        first.proceed(meetingID: meetingID, store: store)

        #expect(store.hasSeenDisclosure)
        #expect(first.pendingPayload == nil)
        #expect(first.activePayload == payload)
        #expect(first.isSharePresented(for: meetingID))

        var later = ReportShareDisclosureState()
        later.request(
            payload,
            meetingID: meetingID,
            disclosureSeen: store.hasSeenDisclosure
        )

        #expect(later.pendingPayload == nil)
        #expect(later.activePayload == payload)
    }

    @Test("a meeting transition invalidates pending and active report shares")
    func meetingTransitionInvalidatesShareRequests() {
        let oldMeeting = MeetingID()
        let newMeeting = MeetingID()
        let payload = ReportSharePayload(text: "OLD_REPORT")
        var pending = ReportShareDisclosureState()
        pending.request(payload, meetingID: oldMeeting, disclosureSeen: false)

        #expect(!pending.isDisclosurePresented(for: newMeeting))
        pending.discardRequests(notMatching: newMeeting)
        #expect(pending.pendingPayload == nil)

        var active = ReportShareDisclosureState()
        active.request(payload, meetingID: oldMeeting, disclosureSeen: true)

        #expect(!active.isSharePresented(for: newMeeting))
        active.discardRequests(notMatching: newMeeting)
        #expect(active.activePayload == nil)
    }

    @Test("native report share receives only the selected report text")
    @MainActor
    func reportShareActivityItemsContainOnlyText() throws {
        let items = ReportShareSheet.activityItems(text: "SHARE_SENTINEL")

        #expect(items.count == 1)
        #expect(try #require(items.first as? String) == "SHARE_SENTINEL")
    }

    @Test("report share lifecycle completes once when activity finishes first")
    @MainActor
    func reportShareLifecycleActivityFirst() {
        var completions = 0
        let lifecycle = ReportShareLifecycle { completions += 1 }

        lifecycle.activityDidFinish()
        lifecycle.presentationEnded()

        #expect(completions == 1)
    }

    @Test("report share lifecycle completes once when presentation ends first")
    @MainActor
    func reportShareLifecyclePresentationFirst() {
        var completions = 0
        let lifecycle = ReportShareLifecycle { completions += 1 }

        lifecycle.presentationEnded()
        lifecycle.activityDidFinish()
        lifecycle.presentationEnded()

        #expect(completions == 1)
    }

    @Test("version labels distinguish reports created seconds apart")
    func versionLabelsIncludeSecondsAndSelectionIsExplicit() {
        let first = report("first", at: 1)
        let second = report("second", at: 2)
        var state = MeetingReportsPresentation(reports: [second, first])
        let locale = Locale(identifier: "en_US_POSIX")
        let timeZone = TimeZone(secondsFromGMT: 0)!

        let firstLabel = MeetingReportsPresentation.versionLabel(
            first,
            locale: locale,
            timeZone: timeZone
        )
        let secondLabel = MeetingReportsPresentation.versionLabel(
            second,
            locale: locale,
            timeZone: timeZone
        )

        #expect(firstLabel != secondLabel)
        #expect(state.isShownVersion(second))
        #expect(!state.isShownVersion(first))

        state.select(first.runID)

        #expect(state.isShownVersion(first))
        #expect(!state.isShownVersion(second))
    }

    @Test("version labels identify each stored format")
    func versionLabelsUseStoredTemplate() {
        let minutes = report("minutes", at: 1)
        let summary = report("summary", at: 1, template: .basicSummary)
        let locale = Locale(identifier: "en_US")

        #expect(MeetingReportsPresentation.versionLabel(minutes, locale: locale).hasPrefix("Full minutes"))
        #expect(MeetingReportsPresentation.versionLabel(summary, locale: locale).hasPrefix("Short summary"))
    }

    @Test("a customized version label keeps the name stored with the report")
    func customizedVersionLabelKeepsStoredName() {
        let standard = Template.meetingMinutes
        let customized = Template(
            id: standard.id,
            name: "Board Minutes",
            description: standard.description,
            version: standard.version + 1,
            sections: standard.sections,
            prompts: standard.prompts
        )
        let result = report("minutes", at: 1, template: customized)
        #expect(MeetingReportsPresentation.versionLabel(result).hasPrefix("Board Minutes"))
    }

    @Test("meeting preferences restore the picked report and reset when the meeting changes")
    func meetingPreferencesScope() {
        let meetingID = MeetingID()
        let first = report("old", at: 1)
        let latest = report("latest", at: 2)
        let endpoint = TextModelEndpointSnapshot(
            id: UUID(),
            name: "Endpoint",
            baseURL: URL(string: "https://example.test/v1")!,
            modelID: "fixture",
            requiresAPIKey: false
        )
        var preferences = MeetingReportPreferences()
        preferences.selectMeeting(meetingID, defaultEndpoint: nil)
        preferences.format = .fullMinutes
        preferences.endpoint = endpoint
        preferences.selectedRunID = first.runID

        preferences.selectMeeting(meetingID, defaultEndpoint: nil)
        var reopened = MeetingReportsPresentation(selectedRunID: preferences.selectedRunID)
        reopened.reconcile(reports: [latest, first], jobs: [])
        #expect(reopened.shownReport?.runID == first.runID)
        #expect(preferences.format == .fullMinutes)
        #expect(preferences.endpoint == endpoint)

        preferences.selectMeeting(MeetingID(), defaultEndpoint: nil)
        #expect(preferences.selectedRunID == nil)
        #expect(preferences.format == nil)
        #expect(preferences.endpoint == nil)
    }

    @Test(
        "Apple availability maps all states",
        arguments: [
            (TextModelAvailability.available, true, String?.none),
            (
                .unavailable(.deviceNotEligible),
                false,
                "This device does not support Apple Intelligence."
            ),
            (
                .unavailable(.appleIntelligenceNotEnabled),
                false,
                "Apple Intelligence is not enabled."
            ),
            (
                .unavailable(.modelNotReady),
                false,
                "The Apple Intelligence model is not available yet."
            ),
            (
                .unavailable(.unknown),
                false,
                "The text model is currently unavailable."
            ),
        ]
    )
    func appleAvailability(
        availability: TextModelAvailability,
        canGenerate: Bool,
        message: String?
    ) {
        let presentation = MeetingReportsAvailabilityPresentation(availability)

        #expect(presentation.canGenerate == canGenerate)
        #expect(presentation.message.map(english) == message)
    }

    @Test("external notice names exactly the outbound classes")
    func externalNoticeNamesExactClasses() throws {
        for mask in 0..<8 {
            let disclosure = disclosure(
                transcript: mask & 1 != 0,
                participants: mask & 2 != 0,
                notes: mask & 4 != 0
            )
            let endpoint = TextModelEndpoint(
                name: "LM Studio",
                baseURL: URL(string: "https://models.example.com/v1")!,
                modelID: "gemma-3",
                requiresAPIKey: true,
                hosting: .cloud,
                dialect: .openAICompatible,
                contextWindowTokens: TextModelEndpoint.defaultContextWindowTokens
            )

            let notice = try ExternalModelNotice(
                endpoint: endpoint,
                disclosure: disclosure,
                localDeviceDescription: "this iPad"
            )

            #expect(notice.text.contains("LM Studio"))
            #expect(notice.text.contains("models.example.com"))
            #expect(!notice.text.contains("/v1"))
            #expect(!notice.text.contains("gemma-3"))
            #expect(notice.text.contains(
                "Audio, structured profile email fields, and attachments are not added to the model input."
            ))
            #expect(notice.text.contains(
                "Email addresses written into the meeting text or the notes are included with it."
            ))
            #expect(!notice.text.contains("email addresses and attached documents stay"))
            for dataClass in PromptDataClass.allCases {
                #expect(
                    notice.text.components(separatedBy: dataClass.displayName).count - 1
                        == (disclosure.classes.contains(dataClass) ? 1 : 0)
                )
            }
        }
    }

    @Test("local HTTP notice is explicit about plaintext")
    func localHTTPNoticeIsExplicit() throws {
        let endpoint = TextModelEndpoint(
            name: "LM Studio",
            baseURL: URL(string: "http://100.64.1.2:1234/v1")!,
            modelID: "gemma-3",
            requiresAPIKey: false,
            hosting: .selfHosted,
            dialect: .openAICompatible,
            contextWindowTokens: TextModelEndpoint.defaultContextWindowTokens
        )

        let notice = try ExternalModelNotice(
            endpoint: endpoint,
            disclosure: disclosure(transcript: true, participants: false, notes: false),
            localDeviceDescription: "this iPad"
        )

        #expect(notice.isPlaintext)
        #expect(notice.text.contains("not encrypted"))
    }

    private func job(status: Job.Status) -> Job {
        Job(kind: .templateRender, meetingID: MeetingID(), status: status)
    }

    private func english(_ resource: LocalizedStringResource) -> String {
        var resource = resource
        resource.locale = Locale(identifier: "en")
        return String(localized: resource)
    }

    private func report(
        _ markdown: String,
        at timestamp: TimeInterval,
        modelVersion: String? = nil,
        runID: RunID = RunID(),
        template: Template = .meetingMinutes
    ) -> StoredTemplateResult {
        StoredTemplateResult(
            runID: runID,
            result: TemplateResult(
                markdown: markdown,
                template: template,
                engine: EngineDescriptor(
                    name: "fixture",
                    version: "1",
                    modelVersion: modelVersion
                ),
                revisionID: RevisionID(),
                createdAt: Date(timeIntervalSince1970: timestamp)
            )
        )
    }

    private func disclosure(
        transcript: Bool,
        participants: Bool,
        notes: Bool
    ) -> OutboundDisclosure {
        OutboundDisclosure(
            transcript: TranscriptRevision(
                meetingID: MeetingID(),
                origin: .legacyImport,
                turns: transcript ? [TranscriptTurn(start: 0, end: 1, segments: [])] : []
            ),
            context: RenderContext(
                userNotes: notes ? "notes" : nil,
                participants: participants ? ["Ada"] : []
            )
        )
    }
}
