import StenoDomain
import SwiftUI

/// The app's frame.
///
/// Adapts between a native `TabView` in compact width (iPhone) and a
/// `NavigationSplitView` in regular width (iPad), both driven by the same
/// window-local `NavigationRouter`.
struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var meetingTransferSceneID = MeetingTransferSceneID()
    @State private var restoreFailure: String?
    @State private var dismissedUndoID: UUID?
    @State private var sidebarRevealEvents = IOSSidebarRevealEventState()
    @State private var homePath: [SidebarItem] = []
    @State private var libraryPath: [SidebarItem] = []
    @State private var chatPath: [SidebarItem] = []
    @State private var chatDraft = LibraryChatDraft()
    /// The layout kept while `router.holdsLayout` is set.
    @State private var heldLayoutIsCompact: Bool?

    /// Each window starts on Home with an explicit matching sidebar selection.
    @State private var router = NavigationRouter()

    /// Explicit rather than left to `NavigationSplitView`'s own default: once
    /// the sidebar collapses (a compact rotation, a manual swipe) it has no
    /// other way back without this binding.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    private var isCompact: Bool { heldLayoutIsCompact ?? (sizeClass == .compact) }

    var body: some View {
        @Bindable var router = router
        VStack(spacing: 0) {
            // Only when the user is somewhere else. On the recording screen
            // itself the strip would repeat what fills the screen already.
            if model.recording.isActive, !isShowingRecordingScreen {
                RecordingStrip(router: router)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            interruptionBanner
            involuntaryStopBanner
            startupBanners
            trashUndoBanner
            adaptiveRoot
        }
        .alert("Restore meeting", isPresented: Binding(get: { restoreFailure != nil }, set: { if !$0 { restoreFailure = nil } })) {
            Button("OK") { restoreFailure = nil }
        } message: { Text(restoreFailure ?? "") }
        .animation(.default, value: model.recording.isActive)
        .focusedSceneValue(router)
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { model.recording.withdrawStopNotification() }
        }
        .alert(
            router.meetingActionAlert?.title ?? "Meeting",
            isPresented: meetingActionAlertIsPresented
        ) {
            Button("OK") { router.meetingActionAlert = nil }
        } message: {
            Text(router.meetingActionAlert?.message ?? "")
        }
        .onAppear {
            model.registerMeetingTransferScene(meetingTransferSceneID)
        }
        .onDisappear {
            model.unregisterMeetingTransferScene(meetingTransferSceneID)
        }
        .onOpenURL { url in
            guard url.pathExtension.caseInsensitiveCompare("stenomeeting") == .orderedSame else {
                return
            }
            model.previewMeetingPackage(at: url, sceneID: meetingTransferSceneID)
        }
        .onChange(of: model.selectedMeetingID) { _, _ in
            consumeSelectedMeetingIfAvailable()
        }
        .onChange(of: model.meetings.map(\.id), initial: true) { _, _ in
            consumeSelectedMeetingIfAvailable()
        }
        .onChange(of: model.removedMeetingIDs, initial: true) { _, removedMeetingIDs in
            router.reconcileSelectedMeeting(removedMeetingIDs: removedMeetingIDs)
            pruneRemovedMeetingsFromCompactPaths(removedMeetingIDs)
        }
        .onChange(of: router.holdsLayout) { _, holds in
            heldLayoutIsCompact = holds ? isCompact : nil
        }
        .onChange(of: isCompact) { _, isCompact in
            if isCompact { showSelectionInCompactLayout() }
        }
        .onChange(of: model.recording.isActive) { _, isActive in
            if !isActive { removeFinishedRecordingFromPaths() }
        }
        .onChange(of: router.selection) { _, newSelection in
            guard isCompact else { return }
            syncCompactNavigation(to: newSelection)
        }
        .onChange(of: homePath) { _, path in
            guard isCompact, router.compactTab == .home else { return }
            router.selection = path.last ?? .home
        }
        .onChange(of: libraryPath) { _, path in
            guard isCompact, router.compactTab == .library else { return }
            if let last = path.last {
                router.selection = last
            } else if case .meeting = router.selection {
                router.selection = .home
            } else if router.selection == .recording {
                router.selection = .home
            }
        }
        .onChange(of: chatPath) { _, path in
            guard isCompact, router.compactTab == .chat else { return }
            router.selection = path.last ?? .chat
        }
        .onChange(of: router.compactTab) { _, tab in
            guard isCompact else { return }
            switch tab {
            case .home:
                router.selection = homePath.last ?? .home
            case .library:
                if let last = libraryPath.last {
                    router.selection = last
                } else if let selection = router.selection,
                          selection == .recording || homePath.contains(selection) {
                    // The list is showing. What the other tab has open is not.
                    router.selection = .home
                }
            case .chat:
                router.selection = chatPath.last ?? .chat
            }
        }
        .task {
            consumeSelectedMeetingIfAvailable()
        }
        .sheet(
            isPresented: Binding(
                get: { model.isPresentingMeetingTransfer(in: meetingTransferSceneID) },
                set: { if !$0 { model.dismissMeetingTransferSheet(for: meetingTransferSceneID) } }
            )
        ) {
            MeetingTransferImportSheet(sceneID: meetingTransferSceneID)
                .environment(model)
        }
        .sheet(
            isPresented: $router.isSettingsPresented,
            onDismiss: { router.dismissSettings() }
        ) {
            SettingsView(initialDestination: router.settingsDestination)
                .environment(model)
        }
    }

    private var currentCompactSelection: SidebarItem {
        switch router.compactTab {
        case .home: homePath.last ?? .home
        case .library: libraryPath.last ?? .home
        case .chat: chatPath.last ?? .chat
        }
    }

    private var isShowingRecordingScreen: Bool {
        if isCompact {
            switch router.compactTab {
            case .home: return homePath.last == .recording
            case .library: return libraryPath.last == .recording
            case .chat: return chatPath.last == .recording
            }
        }
        return router.selection == .recording
    }

    @ViewBuilder
    private var adaptiveRoot: some View {
        if isCompact {
            compactTabView
        } else {
            splitView
        }
    }

    private var compactTabView: some View {
        @Bindable var router = router
        return TabView(selection: $router.compactTab) {
            Tab("Home", systemImage: "house", value: CompactTab.home) {
                NavigationStack(path: $homePath) {
                    compactStartupOrContent {
                        HomeView(router: router)
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button {
                                        router.openSettings()
                                    } label: {
                                        Label("Settings", systemImage: "gearshape")
                                    }
                                    .accessibilityIdentifier("home-settings")
                                }
                            }
                    }
                    .navigationDestination(for: SidebarItem.self) { item in
                        compactDestination(for: item)
                    }
                }
            }

            Tab("Library", systemImage: "folder", value: CompactTab.library) {
                NavigationStack(path: $libraryPath) {
                    compactStartupOrContent {
                        MeetingSidebarView(
                            selection: $router.selection,
                            router: router,
                            revealRequest: sidebarRevealEvents.pending,
                            onRevealApplied: completeSidebarReveal,
                            isCompactLibrary: true
                        )
                    }
                    .navigationDestination(for: SidebarItem.self) { item in
                        compactDestination(for: item)
                    }
                }
            }

            Tab("Chat", systemImage: "bubble.left.and.bubble.right", value: CompactTab.chat) {
                NavigationStack(path: $chatPath) {
                    compactStartupOrContent {
                        LibraryChatView(draft: $chatDraft)
                            .toolbar {
                                ToolbarItem(placement: .topBarLeading) {
                                    Button {
                                        router.openSettings()
                                    } label: {
                                        Label("Settings", systemImage: "gearshape")
                                    }
                                    .accessibilityIdentifier("chat-settings")
                                }
                            }
                    }
                    .navigationDestination(for: SidebarItem.self) { item in
                        compactDestination(for: item)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func compactStartupOrContent<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        switch model.startupState {
        case .opening:
            IOSStartupOpeningView()
        case .failed(let failure):
            IOSStartupFailedView(failure: failure) {
                await model.retryStartup()
            }
        case .ready:
            content()
        }
    }

    @ViewBuilder
    private func compactDestination(for item: SidebarItem) -> some View {
        switch item.detailRoute {
        case .meeting(let id):
            if model.meetings.contains(where: { $0.id == id }) {
                MeetingDetailView(
                    meetingID: id,
                    router: router,
                    showAudioReadiness: { router.openSettings(.audioReadiness) }
                )
            } else {
                ContentUnavailableView(
                    "Meeting not found",
                    systemImage: "questionmark.folder"
                )
            }
        case .recording:
            RecordingView(router: router)
        case .readiness:
            AudioReadinessView(session: model.audioSession)
        case .languageModels:
            TextModelSettingsView()
        case .transcriptionModels:
            TranscriptionModelSettingsView()
        case .demoData:
            DemoDataSettingsView()
        case .chat:
            LibraryChatView(draft: $chatDraft)
        case .home:
            HomeView(router: router)
        }
    }

    private func syncCompactNavigation(to selection: SidebarItem?) {
        guard let selection else { return }
        if let settingsDestination = SettingsDestination(sidebarItem: selection) {
            router.openSettings(settingsDestination)
            router.selection = currentCompactSelection
            return
        }
        switch selection {
        case .home:
            if router.compactTab == .home {
                if !homePath.isEmpty { homePath.removeAll() }
            }
        case .chat:
            router.compactTab = .chat
            if !chatPath.isEmpty { chatPath.removeAll() }
        case .meeting:
            if !model.recording.isActive {
                // The meeting takes the place of the recording it came from,
                // whichever tab that was opened in.
                homePath.removeAll { $0 == .recording }
                libraryPath.removeAll { $0 == .recording }
                chatPath.removeAll { $0 == .recording }
            }
            switch router.compactTab {
            case .home:
                if homePath.last != selection { homePath.append(selection) }
            case .library:
                if libraryPath.last != selection { libraryPath.append(selection) }
            case .chat:
                router.compactTab = .library
                if libraryPath.last != selection { libraryPath.append(selection) }
            }
        case .recording:
            switch router.compactTab {
            case .home:
                if homePath.last != .recording { homePath.append(.recording) }
            case .library:
                if libraryPath.last != .recording { libraryPath.append(.recording) }
            case .chat:
                if chatPath.last != .recording { chatPath.append(.recording) }
            }
        case .readiness, .languageModels, .transcriptionModels, .demoData:
            break
        }
    }

    /// Stopping does not always change the selection, for example when the
    /// meeting is already open. The screen in front stays, it may have to say
    /// why the recording ended.
    private func removeFinishedRecordingFromPaths() {
        func cleaned(_ path: [SidebarItem], in tab: CompactTab) -> [SidebarItem] {
            let others = path.filter { $0 != .recording }
            let isInFront = isCompact && router.compactTab == tab && path.last == .recording
            return isInFront ? others + [.recording] : others
        }
        homePath = cleaned(homePath, in: .home)
        libraryPath = cleaned(libraryPath, in: .library)
        chatPath = cleaned(chatPath, in: .chat)
    }

    /// The tabs keep their own paths, which know nothing of what was opened in
    /// the columns.
    private func showSelectionInCompactLayout() {
        switch router.selection {
        case .meeting, .recording:
            if router.compactTab == .chat { router.compactTab = .home }
            let path = router.selection.map { [$0] } ?? []
            if router.compactTab == .home { homePath = path } else { libraryPath = path }
        case .home, .none:
            router.compactTab = .home
            homePath.removeAll()
        case .chat, .readiness, .languageModels, .transcriptionModels, .demoData:
            syncCompactNavigation(to: router.selection)
        }
    }

    private func pruneRemovedMeetingsFromCompactPaths(_ removedMeetingIDs: Set<MeetingID>) {
        guard !removedMeetingIDs.isEmpty else { return }
        let isRemoved: (SidebarItem) -> Bool = { item in
            if case .meeting(let id) = item { return removedMeetingIDs.contains(id) }
            return false
        }
        homePath.removeAll(where: isRemoved)
        libraryPath.removeAll(where: isRemoved)
        chatPath.removeAll(where: isRemoved)
    }

    /// The strip disappears together with the recording. Without this, a
    /// recording that ended while the user was elsewhere in the app would
    /// look exactly like one that never ran.
    @ViewBuilder
    private var interruptionBanner: some View {
        if model.canContinueInterruptedRecording, !isShowingRecordingScreen {
            HStack(spacing: 12) {
                Label("The recording was interrupted.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Spacer(minLength: 0)
                Button("Continue recording") {
                    Task {
                        if await model.continueInterruptedRecording() { router.selection = .recording }
                    }
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("recording-continue-banner")
                Button("Dismiss", systemImage: "xmark") { model.recording.dismissInterruption() }
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .font(.callout)
            .padding(.horizontal)
            .background(.bar)
        }
    }

    /// Without this the reason would only be on the recording screen, which a
    /// new recording clears.
    @ViewBuilder
    private var involuntaryStopBanner: some View {
        if let reason = model.recording.involuntaryStop,
           !model.recording.isActive,
           !model.canContinueInterruptedRecording,
           !isShowingRecordingScreen {
            HStack(spacing: 12) {
                Label(
                    RecordingPresentation.involuntaryStopText(reason),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .foregroundStyle(.orange)
                Spacer(minLength: 0)
                Button("Dismiss", systemImage: "xmark") { model.recording.dismissInvoluntaryStop() }
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .font(.callout)
            .padding(.horizontal)
            .background(.bar)
        }
    }

    @ViewBuilder
    private var trashUndoBanner: some View {
        if let receipt = model.pendingTrashUndo, receipt.id != dismissedUndoID {
            HStack(spacing: 12) {
                Text("Moved to Trash").lineLimit(1)
                Spacer(minLength: 0)
                Button("Undo") {
                    Task {
                        do {
                            if let id = try await model.restoreLastTrashedMeeting() { router.select(.meeting(id)) }
                        } catch { restoreFailure = String(localized: "The meeting could not be restored.") }
                    }
                }
                .frame(minHeight: 44)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(model.libraryActionIsInFlight)
                .accessibilityHint(receipt.title)
                Button("Dismiss", systemImage: "xmark") { dismissedUndoID = receipt.id }
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .padding(.horizontal)
            .background(.bar)
        }
    }

    private func consumeSelectedMeetingIfAvailable() {
        guard let meetingID = model.consumeSelectedMeetingIDIfAvailable(
            for: meetingTransferSceneID
        ) else {
            return
        }
        if isCompact {
            // Tabs are built on demand, so nothing may be there to reveal it.
            router.compactTab = .library
            libraryPath = [.meeting(meetingID)]
            router.selection = .meeting(meetingID)
            return
        }
        sidebarRevealEvents.request(meetingID)
    }

    private var meetingActionAlertIsPresented: Binding<Bool> {
        Binding(
            get: { router.meetingActionAlert != nil },
            set: { if !$0 { router.meetingActionAlert = nil } }
        )
    }

    private func completeSidebarReveal(
        _ request: IOSSidebarRevealRequest,
        selection: SidebarItem
    ) {
        guard selection == .meeting(request.meetingID),
              sidebarRevealEvents.consume(request)
        else { return }
        router.selection = isCompact
            ? MeetingTransferNavigation.compactSelection(for: request.meetingID)
            : MeetingTransferNavigation.splitSelection(for: request.meetingID)
    }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            MeetingSidebarView(
                selection: $router.selection,
                router: router,
                revealRequest: sidebarRevealEvents.pending,
                onRevealApplied: completeSidebarReveal
            )
        } detail: {
            startupDetail
        }
    }

    @ViewBuilder
    private var startupBanners: some View {
        ForEach(model.startupWarnings.indices, id: \.self) { index in
            Label {
                Text(model.startupWarnings[index].message)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .font(.callout)
            .foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
        ForEach(model.libraryIssues) { issue in
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Label {
                    Text(issue.explanation)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(issue.retryTitle) {
                    Task { await model.retryLibraryIssue(issue) }
                }
                .buttonStyle(.bordered)
            }
            .font(.callout)
            .foregroundStyle(Steno.Colors.error)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
        if let notice = model.actionNotice {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Label {
                    Text(notice.message)
                } icon: {
                    Image(systemName: "info.circle")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Dismiss") { model.clearActionNotice() }
                    .buttonStyle(.borderless)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    @ViewBuilder
    private var startupDetail: some View {
        switch model.startupState {
        case .opening:
            IOSStartupOpeningView()
        case .failed(let failure):
            IOSStartupFailedView(failure: failure) {
                await model.retryStartup()
            }
        case .ready:
            selectedDetail
        }
    }

    @ViewBuilder
    private var selectedDetail: some View {
        switch router.selection?.detailRoute {
            case .chat:
                LibraryChatView(draft: $chatDraft)
            case .home:
                HomeView(router: router)
            case .meeting(let id):
                if model.meetings.contains(where: { $0.id == id }) {
                    MeetingDetailView(
                        meetingID: id,
                        router: router,
                        showAudioReadiness: { router.openSettings(.audioReadiness) }
                    )
                } else {
                    ContentUnavailableView(
                        "Meeting not found",
                        systemImage: "questionmark.folder"
                    )
                }
            case .readiness:
                AudioReadinessView(session: model.audioSession)
            case .languageModels:
                TextModelSettingsView()
            case .transcriptionModels:
                TranscriptionModelSettingsView()
            case .demoData:
                DemoDataSettingsView()
            case .recording, .none:
                RecordingView(router: router)
        }
    }
}

struct IOSStartupOpeningView: View {
    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text(IOSStartupState.opening.title)
                .font(.headline)
            Text("Steno is checking and opening the local library.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .navigationTitle("StenoAI")
    }
}

struct IOSStartupFailedView: View {
    let failure: IOSStartupFailure
    let retry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label(failure.title, systemImage: "externaldrive.badge.xmark")
        } description: {
            Text(failure.explanation)
        } actions: {
            Button("Try Again") {
                Task { await retry() }
            }
            .buttonStyle(.borderedProminent)
        }
        .navigationTitle("StenoAI")
    }
}

/// One selection type for both widths.
///
/// `NavigationSplitView` only pushes in compact width when the sidebar row is
/// an actual selection; a button that quietly swaps the detail view works on
/// iPad and does nothing visible on iPhone. Routing meetings and tools through
/// the same selection keeps both widths on one mechanism.
enum SidebarItem: Hashable {
    case meeting(MeetingID)
    case chat
    case home
    case recording
    case readiness
    case languageModels
    case transcriptionModels
    case demoData

    var detailRoute: SidebarDetailRoute {
        switch self {
        case .meeting(let meetingID):
            .meeting(meetingID)
        case .chat:
            .chat
        case .home:
            .home
        case .recording:
            .recording
        case .readiness:
            .readiness
        case .languageModels:
            .languageModels
        case .transcriptionModels:
            .transcriptionModels
        case .demoData:
            .demoData
        }
    }

    var toolTitle: String {
        switch self {
        case .demoData:
            String(localized: DemoDataPresentation.toolTitle)
        default:
            ""
        }
    }

    var systemImage: String {
        switch self {
        case .demoData: "rectangle.3.group"
        default: ""
        }
    }
}

enum SidebarDetailRoute: Equatable {
    case meeting(MeetingID)
    case chat
    case home
    case recording
    case readiness
    case languageModels
    case transcriptionModels
    case demoData
}

/// Importe verwenden in beiden Breiten dieselbe vorhandene Navigation statt
/// eine Detail-Sonderroute zu praesentieren.
enum MeetingTransferNavigation {
    static func compactSelection(for meetingID: MeetingID) -> SidebarItem {
        .meeting(meetingID)
    }

    static func splitSelection(for meetingID: MeetingID) -> SidebarItem {
        .meeting(meetingID)
    }
}
