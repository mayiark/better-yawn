import Foundation
import Testing
@testable import YawnCore

// Two agents that need the user at the same time.

private let terminal = HostApp(pid: 10, name: "Terminal", url: URL(fileURLWithPath: "/T.app"))
private let chat = HostApp(pid: 20, name: "ChatGPT", url: URL(fileURLWithPath: "/C.app"))

/// Someone at an open, unlocked Mac with another app in front. "a" and "b" run in Terminal, "c" in ChatGPT.
private struct Desk {
    var rules = PopUpRules(opened: 0, yawn: 99), now = 5.0
    var questions: [AgentQuestion] = []

    init() { tell(.front(50)); tell(.screen(visible: true)); wait(5) }
    mutating func tell(_ event: PopUpRules.Event) { rules.handle(event, now: now) }
    mutating func wait(_ seconds: Double) {
        let end = now + seconds
        while let next = rules.nextCheck, next <= end { now = next; tell(.timePassed) }
        now = end
    }
    mutating func send() { tell(.questions(questions, apps: ["a": terminal, "b": terminal, "c": chat])) }
    mutating func ask(_ sessions: String...) {
        for session in sessions { questions.append(.init(session: session, agent: session == "c" ? .codex : .claude, asked: now)) }
        send()
    }
    mutating func answer(_ session: String) { questions.removeAll { $0.session == session }; send() }
    var shown: [String] { if case .agents(let askers) = rules.popUp { askers.map(\.session) } else { [] } }
}

@Test func openingOneAppLeavesTheOtherAgentOnScreen() {
    var desk = Desk()
    desk.ask("a", "c"); desk.wait(6)
    #expect(desk.shown == ["a", "c"])
    desk.tell(.opened(terminal)); desk.tell(.front(10))
    #expect(desk.shown == ["c"])
    desk.wait(7.5); #expect(desk.shown == ["c"], "it gets its full time")
    desk.wait(0.5); #expect(desk.shown == [])
    desk.wait(600); #expect(desk.shown == [] && desk.rules.nextCheck == nil, "both were on screen once")
}

@Test func openingAnAppIsAboutEveryoneInIt() {
    var desk = Desk()
    desk.ask("a", "b"); desk.wait(2)
    desk.tell(.opened(terminal))
    #expect(desk.shown == [])
    desk.wait(60); #expect(desk.shown == [])
}

@Test func closingIsAboutEveryone() {
    var desk = Desk()
    desk.ask("a", "c"); desk.wait(2)
    desk.tell(.closed); desk.wait(60)
    #expect(desk.shown == [])
}

@Test func anAnswerLeavesTheOtherItsFullTime() {
    var desk = Desk()
    desk.ask("a", "c"); desk.wait(8.5); desk.answer("a")
    #expect(desk.shown == ["c"])
    desk.wait(7.5); #expect(desk.shown == ["c"])
    desk.wait(0.5); #expect(desk.shown == [])
}

@Test func anAnsweredQuestionThatComesBackIsNotNews() {
    var desk = Desk()
    desk.ask("a"); desk.wait(3)
    let same = desk.questions
    desk.answer("a"); #expect(desk.shown == [])
    desk.wait(20); desk.questions = same; desk.send(); desk.wait(20)
    #expect(desk.shown == [], "the command it was about has ended")
    desk.answer("a"); desk.ask("a"); desk.wait(1.1)
    #expect(desk.shown == ["a"], "its next one is")
}

@Test func theSecondOneIsNotLostWhenTheFirstIsClosedJustBefore() {
    var desk = Desk()
    desk.ask("a"); desk.wait(3); desk.ask("c"); desk.wait(0.5)
    #expect(desk.shown == ["a"])
    desk.tell(.opened(terminal)); #expect(desk.shown == [])
    desk.wait(0.9); #expect(desk.shown == [], "a moment in between")
    desk.wait(0.2); #expect(desk.shown == ["c"])
}

@Test func bothWaitForTheLid() {
    var desk = Desk()
    desk.ask("a"); desk.wait(3); desk.tell(.lid(closed: true)); desk.ask("c"); desk.wait(600)
    #expect(desk.shown == [])
    desk.tell(.lid(closed: false)); desk.wait(2.1)
    #expect(desk.shown == ["a", "c"])
}

@Test func switchedOffNobodyShows() {
    var desk = Desk()
    desk.tell(.setting(on: false)); desk.ask("a", "c"); desk.wait(60)
    #expect(desk.shown == [])
    desk.tell(.setting(on: true)); desk.wait(60)
    #expect(desk.shown == [], "old questions stay quiet")
}
