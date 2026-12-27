import StenoDomain
import StenoIntelligence
import StenoLibrary
import StenoPipeline
import SwiftUI

/// The next question and the meetings it is about, kept when the view is
/// rebuilt and starts a new chat.
struct LibraryChatDraft: Equatable {
    var text = ""
    private var chosenScope: LibraryChatScope?
    private var chatScope = LibraryChatScope.all

    init() {}

    mutating func choose(_ scope: LibraryChatScope) { chosenScope = scope }

    /// Another chat is shown. Its scope counts only for text written in it.
    mutating func show(chatWith scope: LibraryChatScope) {
        chosenScope = nil
        chatScope = scope
    }

    mutating func sent(in scope: LibraryChatScope) {
        text = ""
        show(chatWith: scope)
    }

    /// The scope a new chat goes on with, which is then the chosen one.
    mutating func restoreScope() -> LibraryChatScope {
        let scope = chosenScope ?? (text.isEmpty ? .all : chatScope)
        chosenScope = scope
        return scope
    }
}

struct LibraryChatView: View {
    @Environment(AppModel.self) private var app
    @Environment(TextModelSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase
    @State private var service: LibraryChatService?
    @State private var session = LibraryChatSession(title: "Chat")
    @State private var savedSession: LibraryChatSession?
    @State private var sessions: [LibraryChatSession] = []
    /// Kept by the window, so that changing its layout does not lose it.
    @Binding var draft: LibraryChatDraft
    @State private var consent = ExternalSendConsent()
    @State private var notice: LocalizedExternalModelNotice?
    @State private var isPreparing = false
    @State private var preparationGeneration: UInt64 = 0
    @State private var submission: Task<Void, Never>?
    @State private var showHistory = false
    @State private var showMeetings = false
    @State private var scopedMeetingIDs: Set<MeetingID> = []
    @State private var errorMessage: String?
    @State private var storage: IOSChatSessionStore?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if session.messages.isEmpty, service?.isActive != true {
                        emptyState
                    }
                    ForEach(session.messages) { message in
                        chatMessageView(message)
                    }
                    if let service, service.isActive {
                        VStack(alignment: .leading, spacing: 6) {
                            assistantLabel
                            switch service.phase {
                            case .asking:
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Thinking…")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            case .answering(let text):
                                MarkdownLiteView(markdown: text)
                            default:
                                EmptyView()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else if case .failed(let message) = service?.phase {
                        Label(LocalizedStringKey(message), systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(Steno.Colors.error)
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("chat-bottom")
                }
                .padding()
                .frame(maxWidth: Steno.Metrics.readableWidth)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: session.messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("chat-bottom", anchor: .bottom)
                }
            }
            .onChange(of: streamingTextLength) { _, _ in
                proxy.scrollTo("chat-bottom", anchor: .bottom)
            }
        }
        .navigationTitle("Chat")
        .safeAreaInset(edge: .bottom) { composer }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Chat history", systemImage: "clock") { reloadHistory(); showHistory = true }
                    .disabled(isBusy)
                Button("New Chat", systemImage: "square.and.pencil") { startNewChat() }
                    .disabled(isBusy)
            }
        }
        .task(id: app.runtimeSnapshot()?.generation) {
            cancel()
            service = LibraryChatService(makeAnswerer: makeAnswerer)
            service?.onFinish = { answer in
                if let answer {
                    session.messages.append(LibraryChatMessage(role: .assistant, text: answer))
                    persist()
                }
            }
            storage = app.runtime.map { IOSChatSessionStore(layout: $0.library.layout) }
            session = LibraryChatSession(title: String(localized: "Chat"))
            savedSession = nil
            session.scope = draft.restoreScope()
            reloadHistory()
        }
        .onDisappear { cancel() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { cancel() }
        }
        .sheet(isPresented: $showHistory) { history }
        .sheet(isPresented: $showMeetings) { meetingPicker }
        .alert("External model", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("Cancel", role: .cancel) { notice = nil }
            Button("Continue") {
                notice = nil
                if consent.accept(current: settings.selectedEndpoint) { submit() }
                else { errorMessage = String(localized: "The model destination changed. Please try again.") }
            }
        } message: { Text(notice?.text ?? "") }
        .alert("Chat", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private var isBusy: Bool { isPreparing || service?.isActive == true }

    private var streamingTextLength: Int {
        if case .answering(let text) = service?.phase {
            return text.count
        }
        return 0
    }

    private var assistantLabel: some View {
        Label("StenoAI", systemImage: "sparkles")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Steno.Colors.brand)
    }

    @ViewBuilder
    private func chatMessageView(_ message: LibraryChatMessage) -> some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 44)
                Text(message.text)
                    .font(Steno.readingBody)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        Steno.Colors.brand.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                assistantLabel
                MarkdownLiteView(markdown: message.text)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 20) {
            ContentUnavailableView(
                "Ask your meetings",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Ask questions about your notes and meeting reports.")
            )
            if app.isReady, !app.meetings.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(starterPrompts, id: \.self) { prompt in
                        Button {
                            draft.text = prompt
                            submit()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "sparkles")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Steno.Colors.brand)
                                Text(prompt)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                                Image(systemName: "arrow.up.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .background(
                                Steno.Colors.surface,
                                in: RoundedRectangle(cornerRadius: Steno.cardRadius, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: Steno.cardRadius, style: .continuous)
                                    .strokeBorder(Steno.Colors.subtleBorder)
                                    .allowsHitTesting(false)
                            }
                        }
                        .buttonStyle(.plain)
                        // Sending one would replace what the user has typed.
                        .disabled(isBusy || !draft.text.isEmpty)
                    }
                }
                .frame(maxWidth: 460)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
    }

    private var starterPrompts: [String] {
        [
            String(localized: "Summarize open action items"),
            String(localized: "What were the key decisions recently?"),
            String(localized: "Which topics came up most often?"),
        ]
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Menu {
                Button("All meetings") { chooseScope(.all) }
                ForEach(app.folders, id: \.id) { folder in
                    Button(folder.name) { chooseScope(.folder(folder.id)) }
                }
                Button("Specific meetings") { showMeetings = true }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.caption.weight(.semibold))
                    Text(scopeTitle)
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Steno.Colors.elevatedSurface, in: Capsule())
            }
            .disabled(isBusy)

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Ask a question", text: $draft.text, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        Steno.Colors.elevatedSurface,
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Steno.Colors.subtleBorder)
                            .allowsHitTesting(false)
                    }
                    .disabled(isBusy)

                if isBusy {
                    Button {
                        cancel()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 38, height: 38)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .tint(.red)
                    .accessibilityLabel("Stop")
                } else {
                    Button {
                        submit()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.subheadline.weight(.bold))
                            .frame(width: 38, height: 38)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .tint(Steno.Colors.brand)
                    .disabled(draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !app.isReady)
                    .accessibilityLabel("Send")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .stenoGlassCard(cornerRadius: Steno.Metrics.pillRadius)
        .shadow(color: Color.black.opacity(0.06), radius: 10, y: 3)
        .frame(maxWidth: Steno.Metrics.readableWidth)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func chooseScope(_ scope: LibraryChatScope) {
        session.scope = scope
        draft.choose(scope)
    }

    private func startNewChat() {
        session = LibraryChatSession(title: String(localized: "Chat"))
        savedSession = nil
        draft.show(chatWith: .all)
    }

    private var scopeTitle: String {
        switch session.scope {
        case .all: String(localized: "All meetings")
        case .folder(let id): app.folders.first { $0.id == id }?.name ?? String(localized: "Folder unavailable")
        case .meetings(let ids): String(localized: "\(ids.count) selected meetings")
        }
    }

    private var history: some View {
        NavigationStack {
            List {
                ForEach(sessions) { stored in
                    Button(stored.title) {
                        session = stored
                        savedSession = stored
                        draft.show(chatWith: stored.scope)
                        showHistory = false
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            do {
                                try storage?.remove(stored)
                                reloadHistory()
                                if session.id == stored.id {
                                    startNewChat()
                                }
                            } catch { errorMessage = String(localized: "The chat could not be deleted.") }
                        }
                    }
                }
            }
            .navigationTitle("Chat history")
            .overlay {
                if sessions.isEmpty {
                    ContentUnavailableView("No chats yet", systemImage: "bubble.left.and.bubble.right",
                        description: Text("Your conversations appear here after you send a question."))
                }
            }
            .toolbar { Button("Done") { showHistory = false } }
        }
    }

    private var meetingPicker: some View {
        NavigationStack {
            List(app.meetings.filter { $0.status != .recording }, id: \.id, selection: $scopedMeetingIDs) { meeting in
                Text(meeting.title)
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Specific meetings")
            .toolbar {
                Button("Done") { chooseScope(.meetings(Array(scopedMeetingIDs))); showMeetings = false }
                    .disabled(scopedMeetingIDs.isEmpty)
            }
            .onAppear {
                if case .meetings(let ids) = session.scope { scopedMeetingIDs = Set(ids) }
            }
        }
    }

    private func submit() {
        guard !isBusy, let service else { return }
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard text.count <= LibraryChatLimits.maximumMessageCharacters else {
            errorMessage = String(localized: "The question is too long."); return
        }
        let endpoint = settings.selectedEndpoint
        let scope = LibraryChatScope.healed(
            session.scope, folders: app.folders, meetings: app.meetings
        )
        if scope != session.scope {
            chooseScope(scope)
            if savedSession != nil, !persist() { return }
        }
        guard !scope.requiresExplicitSelection else {
            scopedMeetingIDs = []
            showMeetings = true
            return
        }
        let sessionID = session.id
        isPreparing = true
        preparationGeneration &+= 1
        let generation = preparationGeneration
        submission = Task { @MainActor in
            defer {
                if preparationGeneration == generation {
                    isPreparing = false
                    submission = nil
                }
            }
            do {
                guard let snapshot = app.runtimeSnapshot(), app.isCurrent(snapshot) else { return }
                let sources = try await LibraryChatSourceCollector.collect(library: snapshot.runtime.library, meetings: app.meetings, scope: scope)
                try Task.checkCancellation()
                guard app.isCurrent(snapshot), session.id == sessionID,
                      settings.selectedEndpoint == endpoint, scenePhase == .active else { return }
                if !consent.permits(endpoint), let endpoint {
                    consent.prepare(endpoint)
                    notice = try LibraryChatSourceCollector.notice(endpoint: endpoint, sources: sources, device: "this device")
                    return
                }
                session.messages.append(LibraryChatMessage(role: .user, text: text))
                if session.messages.count == 1 { session.title = String(text.prefix(60)) }
                guard persist() else { session.messages.removeLast(); return }
                draft.sent(in: scope)
                service.ask(message: text, sources: sources)
            } catch is CancellationError {} catch {
                errorMessage = String(localized: "The meeting content could not be prepared.")
            }
        }
    }

    private func makeAnswerer() throws -> any LiveQueryAnswering {
        if let endpoint = settings.selectedEndpoint {
            return ExternalChatCompletionsLiveQueryStreamer(endpoint: endpoint, resolvingSecret: { id in
                try TextModelKeychain.shared.value(for: TextModelSecretSlot(endpointID: id, configurationRevision: endpoint.configurationRevision))
            })
        }
        return FoundationModelsLiveQueryStreamer()
    }

    private func cancel() {
        preparationGeneration &+= 1
        submission?.cancel()
        submission = nil
        isPreparing = false
        let active = service?.isActive == true
        service?.cancel()
        if active { errorMessage = String(localized: "The answer was interrupted. You can send the question again.") }
    }

    @discardableResult private func persist() -> Bool {
        do {
            guard let storage else { throw CocoaError(.fileNoSuchFile) }
            try storage.save(session, expected: savedSession)
            savedSession = session
            return true
        } catch {
            errorMessage = String(localized: "The chat could not be saved. Another window may have changed it.")
            return false
        }
    }

    private func reloadHistory() {
        do { sessions = try storage?.load() ?? [] }
        catch { errorMessage = String(localized: "The chat history could not be read.") }
    }
}
