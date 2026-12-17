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
