import StenoDomain
import Testing
@testable import Steno

@Suite("Library chat draft")
struct LibraryChatDraftTests {
    private let chosen = LibraryChatScope.meetings([MeetingID()])
    private let other = LibraryChatScope.meetings([MeetingID()])

    @Test("chosen meetings survive a rebuilt view, with or without a question")
    func chosenScopeSurvives() {
        var draft = LibraryChatDraft()
        draft.choose(chosen)
        let beforeTyping = draft.restoreScope()
        #expect(beforeTyping == chosen)

        draft.text = "Question"
        let whileTyping = draft.restoreScope()
        #expect(whileTyping == chosen)

        draft.text = ""
        let afterClearing = draft.restoreScope()
        #expect(afterClearing == chosen)
    }

    @Test("a new chat does not take over the meetings of the one before")
    func newChatStartsWithAllMeetings() {
        var opened = LibraryChatDraft()
        opened.show(chatWith: other)
        let afterOpening = opened.restoreScope()
        #expect(afterOpening == .all)

        var sent = LibraryChatDraft()
        sent.choose(chosen)
        sent.text = "Question"
        sent.sent(in: chosen)
        #expect(sent.text.isEmpty)
        let afterSending = sent.restoreScope()
        #expect(afterSending == .all)
    }

    @Test("a question written in an open chat keeps the meetings of that chat")
    func questionKeepsChatScope() {
        var draft = LibraryChatDraft()
        draft.show(chatWith: other)
        draft.text = "Follow-up"
        let whileTypingInChat = draft.restoreScope()
        #expect(whileTypingInChat == other)

        draft.text = ""
        let afterClearingInChat = draft.restoreScope()
        #expect(afterClearingInChat == other)
    }
}
