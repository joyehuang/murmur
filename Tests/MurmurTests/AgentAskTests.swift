import Foundation
import Testing
@testable import MurmurMac

struct AgentAskTests {
    private func ask(_ id: String, kind: String = "question", message: String = "Deploy now?", expires: Double = 1000) -> AgentAsk {
        AgentAsk(id: id, kind: kind, agent: "Claude Code", title: nil, message: message, expires_at: expires)
    }

    @Test func aQuestionStaysOnScreenUntilItIsClosed() {
        var board = AgentAskBoard()
        board.update([ask("a")], now: 0)
        board.update([ask("a"), ask("b", kind: "permission")], now: 1)
        #expect(board.current?.id == "a")
        #expect(board.waitingCount(now: 1) == 1)
        board.close("a", now: 2)
        #expect(board.current?.id == "b")
        // The server's list can still have an answered question for a moment.
        board.update([ask("a"), ask("b", kind: "permission")], now: 3)
        #expect(board.current?.id == "b")
        board.update([], now: 4)
        #expect(board.current == nil)
    }

    @Test func aRecordingAnswersTheQuestionThatWasReadable() {
        var board = AgentAskBoard()
        let began1 = board.beginAnswer(now: 0)
        #expect(!began1)
        board.update([ask("a", expires: 100)], now: 10)
        // Speech that began as the question popped up was meant for the text field.
        let began2 = board.beginAnswer(now: 10.3)
        #expect(!began2)
        let began3 = board.beginAnswer(now: 11)
        #expect(began3)
        // The question may be replaced or expire while the user speaks; the answer still belongs to it.
        board.update([ask("b")], now: 12)
        board.refresh(now: 200)
        #expect(board.answering?.id == "a")
        #expect(board.current?.id == "a")
        board.endAnswer(now: 201)
        #expect(board.current?.id == "b")
        // It has only just appeared.
        let began4 = board.beginAnswer(now: 201.1)
        #expect(!began4)
    }

    @Test func expiredQuestionsDisappearWithoutTheServer() {
        var board = AgentAskBoard()
        board.update([ask("a", expires: 50)], now: 0)
        #expect(board.nextChange() == 50)
        let began5 = board.beginAnswer(now: 50)
        #expect(!began5)
        #expect(board.current == nil)
    }

    @Test func notificationsAreBriefAndNeverTakeTheRecording() {
        var board = AgentAskBoard()
        let note = ask("n", kind: "notification")
        board.update([note], now: 0)
        #expect(board.current?.id == "n")
        let began6 = board.beginAnswer(now: 5)
        #expect(!began6)
        #expect(board.nextChange() == AgentAskBoard.notificationSeconds)
        board.refresh(now: 8)
        #expect(board.current == nil)
        board.update([note], now: 9)
        #expect(board.current == nil)

        board.update([note, ask("n2", kind: "notification")], now: 10)
        #expect(board.current?.id == "n2")
        board.update([ask("n2", kind: "notification"), ask("q")], now: 11)
        #expect(board.current?.id == "q")
    }

    @Test func summaryShowsTheQuestionOrTheResult() {
        let stop = """
        ## Done

        I fixed the **login page** in `LoginPage.tsx`.

        ```ts
        const ready = user ? true : false
        ```

        - Tests pass. Should I commit this?

        Tell me.
        """
        #expect(ask("a", message: stop).summary == "Tests pass. Should I commit this?")
        #expect(ask("a", message: "修好了 [登录页](https://x.dev)。\n\n细节很长。").summary == "修好了 登录页。")
        #expect(ask("a", message: "```\nonly code\n```").summary.contains("only code"))
    }
}
