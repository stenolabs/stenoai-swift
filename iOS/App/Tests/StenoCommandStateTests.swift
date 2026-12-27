import Foundation
import StenoDomain
import Testing
@testable import Steno

@Suite("Steno commands")
struct StenoCommandStateTests {
    @Test("the app model exposes the shared command action boundary")
    @MainActor
    func appModelBuildsSharedActions() {
        _ = StenoCommandActions(model: AppModel())
    }

    @Test("stop is available while a recording starts, the marker is not")
    func stopIsAvailableWhilePreparing() {
        let preparing = StenoCommandState(
            libraryReady: true,
            recordingState: .preparing,
            recordingReadyForNewRecording: false,
            canEditAnnotations: false,
            hasSelectedMeeting: false
        )
        let recording = StenoCommandState(
            libraryReady: true,
            recordingState: .recording,
            recordingReadyForNewRecording: false,
            canEditAnnotations: true,
            hasSelectedMeeting: true
        )

        #expect(preparing.canStartRecording == false)
        #expect(preparing.canStopRecording)
        #expect(!preparing.canMark)
        #expect(recording.canStopRecording)
        #expect(recording.canMark)
    }

    @Test("recording start depends on library readiness, not speech model readiness")
    func missingSpeechModelDoesNotBlockStart() {
        let ready = StenoCommandState(
            libraryReady: true,
            recordingState: .idle,
            recordingReadyForNewRecording: true,
            canEditAnnotations: false,
            hasSelectedMeeting: false
        )
        let unavailableLibrary = StenoCommandState(
            libraryReady: false,
            recordingState: .idle,
            recordingReadyForNewRecording: true,
            canEditAnnotations: false,
            hasSelectedMeeting: false
        )

        #expect(ready.canStartRecording)
        #expect(!unavailableLibrary.canStartRecording)
    }

    @Test("recording readiness remains a separate start gate")
    func recordingReadinessAlsoGatesStart() {
        let busyRecording = StenoCommandState(
            libraryReady: true,
            recordingState: .idle,
            recordingReadyForNewRecording: false,
            canEditAnnotations: false,
            hasSelectedMeeting: false
        )

        #expect(!busyRecording.canStartRecording)
    }

    @Test("marker is disabled while annotations are not editable")
    func markerNeedsEditableAnnotations() {
        let stopping = StenoCommandState(
            libraryReady: true,
            recordingState: .recording,
            recordingReadyForNewRecording: false,
            canEditAnnotations: false,
            hasSelectedMeeting: false
        )

        #expect(!stopping.canMark)
    }

    @Test("find in transcript requires a selected meeting")
    func findInTranscriptRequiresMeetingSelection() {
        let noSelection = StenoCommandState(
            libraryReady: true,
            recordingState: .idle,
            recordingReadyForNewRecording: true,
            canEditAnnotations: false,
            hasSelectedMeeting: false
        )
        let selectedMeeting = StenoCommandState(
            libraryReady: true,
            recordingState: .idle,
            recordingReadyForNewRecording: true,
            canEditAnnotations: false,
            hasSelectedMeeting: true
        )

        #expect(!noSelection.canFindInTranscript)
        #expect(selectedMeeting.canFindInTranscript)
    }

    @Test("find in transcript requires an available detail and yields to sidebar search")
    @MainActor
    func findInTranscriptRequiresAvailableDetail() {
        let model = AppModel()
        let router = NavigationRouter()
        let meetingID = MeetingID(rawValue: UUID())
        let hostID = UUID()
        router.select(.meeting(meetingID))

        #expect(!StenoCommandState(model: model, router: router).canFindInTranscript)
        router.updateTranscriptSearchHost(UUID(), meetingID: MeetingID(rawValue: UUID()))
        #expect(!StenoCommandState(model: model, router: router).canFindInTranscript)

        router.updateTranscriptSearchHost(hostID, meetingID: meetingID)
        router.updateTranscriptSearchHost(UUID(), meetingID: nil)
        #expect(StenoCommandState(model: model, router: router).canFindInTranscript)

        router.isSidebarSearchPresented = true
        #expect(!StenoCommandState(model: model, router: router).canFindInTranscript)
    }

    @Test("find in transcript targets only the focused window router")
    @MainActor
    func findInTranscriptTargetsFocusedRouter() {
        let first = NavigationRouter()
        let second = NavigationRouter()
        let actions = StenoCommandActions(
            start: {},
            stop: { nil },
            mark: {},
            createDraft: { nil },
            reloadMeetings: {}
        )

        actions.focusTranscriptSearch(in: first)
        actions.focusTranscriptSearch(in: first)

        #expect(first.transcriptSearchFocusRequest == 2)
        #expect(second.transcriptSearchFocusRequest == 0)
    }

    @Test("new meeting keeps the router captured and defers its inspector")
    @MainActor
    func newMeetingKeepsRouterCapturedBeforeAwait() async {
        let first = NavigationRouter()
        let second = NavigationRouter()
        let draft = ControlledMeetingAction()
        let actions = StenoCommandActions(
            start: {},
            stop: { nil },
            mark: {},
            createDraft: { await draft.complete() },
            reloadMeetings: {}
        )
        var focusedRouter: NavigationRouter? = first

        let destinationRouter = focusedRouter
        let task = Task {
            await actions.createDraft(in: destinationRouter)
        }
        await draft.waitUntilEntered()
        focusedRouter = second
        await draft.release()
        await task.value

        #expect(first.selection == .meeting(draft.meetingID))
        #expect(!first.isInspectorPresented)
        #expect(second.selection == .home)
        #expect(!second.isInspectorPresented)
        #expect(focusedRouter === second)
    }

    @Test("start reloads meetings after recording startup completes")
    @MainActor
    func startReloadsMeetingsAfterCompletion() async {
        var events: [String] = []
        let actions = StenoCommandActions(
            start: {
                events.append("start began")
                await Task.yield()
                events.append("start completed")
            },
            stop: { nil },
            mark: {},
            createDraft: { nil },
            reloadMeetings: { events.append("reload") }
        )

        await actions.start()

        #expect(events == ["start began", "start completed", "reload"])
    }

    @Test("stop does not reload meetings a second time")
    @MainActor
    func stopDoesNotDuplicateAppModelsOwnReload() async {
        var events: [String] = []
        let router = NavigationRouter()
        router.select(.recording)
        let actions = StenoCommandActions(
            start: {},
            stop: {
                events.append("stop")
                return nil
            },
            mark: {},
            createDraft: { nil },
            reloadMeetings: { events.append("reload") }
        )

        await actions.stop(in: router)

        #expect(events == ["stop"])
        #expect(router.selection == .recording)
    }

    @Test("stop completion opens the saved meeting only in the requesting window", arguments: [false, true])
    @MainActor
    func stopCompletionUsesTheRequestingRoute(navigatesDuringStop: Bool) async {
        let first = NavigationRouter()
        first.select(.recording)
        let second = NavigationRouter()
        let saved = ControlledMeetingAction()
        let actions = StenoCommandActions(
            start: {},
            stop: { await saved.complete() },
            mark: {},
            createDraft: { nil },
            reloadMeetings: {}
        )

        let task = Task { await actions.stop(in: first) }
        await saved.waitUntilEntered()
        if navigatesDuringStop {
            first.select(.home)
            first.select(.recording)
        }
        await saved.release()
        await task.value

        #expect(first.selection == (navigatesDuringStop ? .recording : .meeting(saved.meetingID)))
        #expect(second.selection == .home)
    }
}

private actor ControlledMeetingAction {
    nonisolated let meetingID = MeetingID()

    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?

    func complete() async -> MeetingID? {
        entered = true
        await withCheckedContinuation { continuation = $0 }
        return meetingID
    }

    func waitUntilEntered() async {
        while !entered {
            await Task.yield()
        }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}
