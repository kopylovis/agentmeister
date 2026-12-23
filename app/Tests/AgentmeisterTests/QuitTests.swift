import AppKit
import Testing
@testable import Agentmeister

/// С открытым листом macOS отменяет выход, пока окно само его не разрешит: кнопка перезапуска в мастере молчала.
@MainActor
@Test func restartIsNotStoppedByAnOpenSheet() {
    let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
    #expect(window.preventsApplicationTerminationWhenModal)
    AppDelegate.allowQuit(over: [window])
    #expect(!window.preventsApplicationTerminationWhenModal)
}

/// ⌘Q закрывал окно правки ввода вместе с набранным текстом, ничего не спросив.
@MainActor
@Test func editedInputHoldsTheQuit() throws {
    _ = NSApplication.shared
    let real = InputEditorModel.present
    defer { InputEditorModel.present = real }
    var asked: [String] = [], answer = NSApplication.ModalResponse.alertFirstButtonReturn
    InputEditorModel.present = { asked.append($0.messageText); return answer }
    let tab = TerminalTab(spec: LaunchSpec(projectName: "p", projectPath: "/tmp", demoScreen: "/dev/null"))
    defer { tab.terminate() }
    let delegate = AppDelegate()
    let model = InputEditorWindow.open(tab, text: "черновик")
    defer { InputEditorWindow.close(tab.id) }
    // правки нет: спрашивать не о чем
    #expect(InputEditorWindow.mayQuit() && asked.isEmpty)
    try #require(model).text = "черновик, который дописали"
    #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel && asked.count == 1)
    answer = .alertSecondButtonReturn
    #expect(InputEditorWindow.mayQuit() && asked.count == 2)
    // согласие выбросить окно не закрывает: выход еще могут отменить в вопросе об агентах
    #expect(InputEditorWindow.raise(tab))
}
