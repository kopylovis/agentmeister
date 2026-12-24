import Testing
@testable import Agentmeister

/// В окне меньше 1132 точек кнопка панели сессии молчала. Теперь она знает, что места нет и что с этим делать.
@Test func theSessionPanelSaysWhyItDoesNotFit() {
    func fit(_ width: Double, projects: Bool = true, panel: Bool = true) -> CardsFit {
        CardsFit(width: width, sidebarWidth: 250, inspectorWidth: 290, wantSidebar: projects, wantInspector: panel)
    }
    #expect(fit(1132).room == .fits && fit(1132).inspector && fit(1132).sidebar)
    #expect(fit(1131).room == .collapseProjects && !fit(1131).inspector && fit(1131).sidebar)
    #expect(fit(958).room == .collapseProjects && fit(957).room == .widen)
    // проекты свернуты: места больше, сворачивать уже нечего
    #expect(fit(958, projects: false).room == .fits && fit(958, projects: false).inspector)
    #expect(fit(957, projects: false).room == .widen && !fit(957, projects: false).inspector)
    // выключенная панель: место есть, кнопка работает
    #expect(fit(1132, panel: false).room == .fits && !fit(1132, panel: false).inspector)
    // совсем узко: проекты сворачиваются в рельсу
    #expect(fit(834).sidebar && !fit(833).sidebar)
    #expect(CardsFit.Room.fits.hint(L("ru")) == nil && CardsFit.Room.widen.hint(L("ru")) != CardsFit.Room.collapseProjects.hint(L("ru")))
}
