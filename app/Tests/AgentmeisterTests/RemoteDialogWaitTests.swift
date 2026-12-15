import Foundation
import Testing
@testable import Agentmeister

@Test func remoteDialogWaitsForTheHookBeforeItsOwnButtons() {
    func dialog(_ q: String) -> RemoteChoice {
        RemoteChoice(kind: "dialog", title: "Bash command", question: q, options: [.init(key: "1", label: "Yes"), .init(key: "2", label: "No")])
    }
    let a = dialog("Do you want to proceed?"), t = Date(timeIntervalSince1970: 1000)
    var w = RemoteDialogWait()
    #expect(w.check("x", nil, now: t) == .show)
    #expect(w.check("x", a, now: t) == .started)
    #expect(w.check("x", a, now: t + 1) == .wait)
    #expect(w.check("y", a, now: t + 1) == .started)  // у каждой вкладки свой отсчет
    #expect(w.check("x", a, now: t + 1.5) == .show)   // хука нет: отвечаем кнопками диалога
    #expect(w.check("x", dialog("Other?"), now: t + 2) == .started)
    // карточка пришла и на нее ответили, а диалог еще на экране: кнопки не мелькают
    #expect(w.check("x", nil, now: t + 3) == .show)
    #expect(w.check("x", dialog("Other?"), now: t + 3.1) == .started)
    // экран долго не смотрели: тот же диалог это уже новый вопрос
    #expect(w.check("x", dialog("Other?"), now: t + 30) == .started)
}
