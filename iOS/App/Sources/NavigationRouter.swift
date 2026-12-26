import Foundation
import Observation
import StenoDomain

/// Top-level tabs used in compact width (iPhone).
enum CompactTab: Hashable {
    case home
    case library
    case chat
}

/// Window-local navigation and inspector state.
///
/// Each `ContentView` instance owns its own router, so two iPad windows never
/// share a selection or an inspector's open/closed state - only the library
/// data behind them (`AppModel`) is process-wide.
@MainActor
@Observable
final class NavigationRouter {
    var selection: SidebarItem? = .home {
        didSet {
            if oldValue != selection { selectionRevision += 1 }
        }
    }
    var compactTab: CompactTab = .home
    var isSettingsPresented = false
    var settingsDestination: SettingsDestination?
    private(set) var selectionRevision: UInt64 = 0
    var isInspectorPresented = false
    /// While set, the window keeps its layout when its width changes. Swapping
    /// tabs for columns would discard what is being typed in a sheet.
    var holdsLayout: Bool { !layoutHolders.isEmpty }
    private var layoutHolders: Set<LayoutHolder> = []

    enum LayoutHolder: Hashable {
        case meeting, participants, speakerReview
    }

    func holdLayout(_ holds: Bool, for holder: LayoutHolder) {
        if holds { layoutHolders.insert(holder) } else { layoutHolders.remove(holder) }
    }
    var isSidebarSearchPresented = false
    var meetingActionAlert: MeetingActionAlert?
    private(set) var transcriptSearchFocusRequest: UInt64 = 0
    private var transcriptSearchHost: (meetingID: MeetingID, id: UUID)?

    func openSettings(_ destination: SettingsDestination? = nil) {
        settingsDestination = destination
        isSettingsPresented = true
    }

    func dismissSettings() {
        isSettingsPresented = false
        settingsDestination = nil
    }

    var selectedMeetingID: MeetingID? {
        guard case .meeting(let id) = selection else { return nil }
        return id
    }

    var canFocusTranscriptSearch: Bool {
        guard let transcriptSearchHost else { return false }
        return selectedMeetingID == transcriptSearchHost.meetingID && !isSidebarSearchPresented
    }

    func updateTranscriptSearchHost(_ id: UUID, meetingID: MeetingID?) {
        if let meetingID, selectedMeetingID == meetingID {
            transcriptSearchHost = (meetingID, id)
        } else if transcriptSearchHost?.id == id {
            transcriptSearchHost = nil
        }
    }

    func select(_ item: SidebarItem) {
        selection = item
    }

    func reconcileSelectedMeeting(removedMeetingIDs: Set<MeetingID>) {
        guard let selectedMeetingID,
              removedMeetingIDs.contains(selectedMeetingID)
        else { return }
        select(.home)
    }

    /// Applies an asynchronous deletion result to this window without
    /// revoking a route the user chose while the deletion was in flight.
    func applyMeetingDeletionCompletion(
        meetingID: MeetingID,
        cleanupWarning: String?
    ) {
        if selectedMeetingID == meetingID {
            select(.home)
        }
        if let cleanupWarning {
            meetingActionAlert = .cleanupWarning(cleanupWarning)
        }
    }

    func applyMeetingDeletionFailure(_ message: String) {
        meetingActionAlert = .deletionFailure(message)
    }

    func showInspector() {
        isInspectorPresented = true
    }

    func toggleInspector() {
        isInspectorPresented.toggle()
    }

    /// An event counter rather than a Boolean: every Cmd-F request remains
    /// observable, including a later request after search focus moved away.
    func requestTranscriptSearchFocus() {
        transcriptSearchFocusRequest += 1
    }
}
