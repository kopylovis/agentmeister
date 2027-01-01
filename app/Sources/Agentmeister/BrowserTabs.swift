import Combine
import SwiftUI
import WebKit

/// Вкладки закрытого окна: адреса и названия живут и после перезапуска. Место на странице и историю вкладки помнит
/// только работающее приложение, на диск они не пишутся.
struct BrowserSaved {
    struct Tab: Codable, Equatable { var url: URL, title: String }
    private struct File: Codable { var tabs: [Tab], current: Int }

    var tabs: [Tab] = []
    var current = 0
    /// WKWebView.interactionState по номеру вкладки.
    var states: [Int: Any] = [:]

    static let limit = 30
    @MainActor private static var alive: [String: BrowserSaved] = [:]

    @MainActor static func load(_ key: String, from defaults: UserDefaults = .standard) -> BrowserSaved {
        if let saved = alive[key] { return saved }
        guard let data = defaults.data(forKey: "browserTabs." + key), let file = try? JSONDecoder().decode(File.self, from: data) else { return .init() }
        return .init(tabs: file.tabs, current: file.current)
    }

    /// Окна каскада больше нет: его вкладки переходят в окно подписки браузера, если там своих еще не было.
    @MainActor static func adopt(_ old: String, into key: String, home: Bool, defaults: UserDefaults = .standard) {
        guard home, load(key, from: defaults).tabs.isEmpty else { return }
        let saved = load(old, from: defaults)
        guard !saved.tabs.isEmpty else { return }
        saved.save(key, to: defaults)
        BrowserSaved().save(old, to: defaults)
    }

    @MainActor func save(_ key: String, to defaults: UserDefaults = .standard) {
        Self.alive[key] = self
        defaults.set(tabs.isEmpty ? nil : try? JSONEncoder().encode(File(tabs: tabs, current: current)), forKey: "browserTabs." + key)
    }
}

/// Вкладки окна браузера. У всех один выход в сеть и одни cookie, у каждой своя страница и своя история.
@MainActor
final class BrowserTabs: ObservableObject {
    let exit: BrowserExit
    @Published private(set) var tabs: [BrowserModel]
    /// Страница вкладки из прошлого раза загружается, когда до нее дошли.
    @Published private(set) var current: BrowserModel {
        didSet { current.wake() }
    }
    /// Закрыли последнюю вкладку.
    var closeWindow: () -> Void = {}
    /// Последнюю вкладку закрыли саму, а не окно вместе с ней: помнить ее не надо.
    private var emptied = false

    init(exit: BrowserExit, saved: BrowserSaved = .init()) {
        self.exit = exit
        var all = saved.tabs.enumerated().map { i, tab in
            let model = BrowserModel(exit: exit)
            model.sleep(tab, state: saved.states[i])
            return model
        }
        if all.isEmpty { all = [BrowserModel(exit: exit)] }
        tabs = all
        current = all.indices.contains(saved.current) ? all[saved.current] : all[0]
        all.forEach { $0.tabs = self }
    }

    /// Что запомнить, когда окно закрывают. Пустые вкладки и страницы без своего адреса в сети не нужны.
    func snapshot() -> BrowserSaved {
        var out = BrowserSaved()
        guard !emptied else { return out }
        for tab in tabs {
            guard out.tabs.count < BrowserSaved.limit, let url = URL(string: tab.address),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !BrowserModel.loopback(url) else { continue }
            if tab === current { out.current = out.tabs.count }
            out.states[out.tabs.count] = tab.state
            out.tabs.append(.init(url: url, title: tab.title))
        }
        return out
    }

    /// Ссылка снаружи: пустая вкладка занимается ей, иначе открывается новая.
    func open(_ url: URL) {
        if !current.blank { new() }
        current.load(url)
    }

    func new() {
        // вторая пустая подряд ни к чему
        if let empty = tabs.first(where: \.blank) { return select(empty) }
        insert(BrowserModel(exit: exit), at: tabs.count)
        select(tabs[tabs.count - 1])
    }

    /// Вкладка из страницы: встает сразу за ней и за теми, что она открыла раньше.
    /// configuration дает WebKit, когда страница открывает окно сама: с ней окна видят друг друга.
    @discardableResult
    func add(from opener: BrowserModel, configuration: WKWebViewConfiguration? = nil, select selected: Bool = true) -> BrowserModel {
        let tab = BrowserModel(exit: exit, configuration: configuration)
        tab.opener = opener
        let at = tabs.firstIndex { $0 === opener }.map { $0 + 1 } ?? tabs.count
        insert(tab, at: tabs[at...].firstIndex { $0.opener !== opener } ?? tabs.count)
        if selected { select(tab) }
        return tab
    }

    private func insert(_ tab: BrowserModel, at index: Int) {
        tab.tabs = self
        tabs.insert(tab, at: index)
    }

    func select(_ tab: BrowserModel) {
        if tab !== current, tabs.contains(where: { $0 === tab }) { current = tab }
    }

    func step(_ by: Int) {
        guard let i = tabs.firstIndex(where: { $0 === current }) else { return }
        select(tabs[(i + by + tabs.count) % tabs.count])
    }

    /// Закрытая вкладка возвращает к той, из которой ее открыли, иначе к соседней. Последняя закрывает окно.
    func close(_ tab: BrowserModel) {
        guard let i = tabs.firstIndex(where: { $0 === tab }) else { return }
        guard tabs.count > 1 else {
            emptied = true
            return closeWindow()
        }
        tabs.remove(at: i)
        if tab === current {
            current = tabs.first { $0 === tab.opener } ?? tabs[min(i, tabs.count - 1)]
        }
        tab.tabs = nil
        tab.drop()
    }

    /// Окно закрывается.
    func closeAll() {
        exit.unhold()
        tabs.forEach { $0.drop() }
    }
}

struct BrowserWindow: View {
    @ObservedObject var tabs: BrowserTabs
    let l: L

    var body: some View { BrowserView(model: tabs.current, tabs: tabs, l: l) }
}

/// Ряд вкладок под строкой адреса. Виден, когда их больше одной.
struct BrowserTabStrip: View {
    @ObservedObject var tabs: BrowserTabs
    let l: L
    @State private var width: CGFloat = 0

    /// Вкладки делят ряд поровну, а когда становятся слишком узкими, ряд прокручивается.
    static func tabWidth(_ width: CGFloat, count: Int) -> CGFloat {
        min(220, max(110, (width - CGFloat(count - 1) * 4) / CGFloat(max(count, 1))))
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(tabs.tabs) { tab in
                        BrowserTabItem(tab: tab, selected: tab === tabs.current, l: l,
                                       select: { tabs.select(tab) }, close: { tabs.close(tab) })
                            .frame(width: Self.tabWidth(width, count: tabs.tabs.count))
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onChange(of: tabs.current.id) { proxy.scrollTo(tabs.current.id) }
        }
        .frame(height: 28)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

private struct BrowserTabItem: View {
    @ObservedObject var tab: BrowserModel
    let selected: Bool
    let l: L
    let select: () -> Void
    let close: () -> Void
    @State private var hover = false

    private var name: String {
        if !tab.title.isEmpty { return tab.title }
        return URL(string: tab.address)?.host() ?? l.newTab
    }

    var body: some View {
        HStack(spacing: 7) {
            // крестик под курсором встает на место значка, как у вкладок главного окна
            ZStack {
                if hover {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 18, height: 18)
                            .background(Circle().fill(Ink.chip))
                    }
                    .buttonStyle(.hoverCircle(.overlay))
                    .help(l.closeTab).accessibilityLabel(l.closeTab)
                } else if tab.loading {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "globe").font(.system(size: 11)).foregroundStyle(Ink.faint)
                }
            }
            .frame(width: 18, height: 18)
            Text(name).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12))
        .foregroundStyle(selected ? Ink.strong : Ink.muted)
        .padding(.leading, 6).padding(.trailing, 10)
        .frame(height: 28)
        .background {
            Capsule().fill(selected ? Ink.thumb : hover ? Ink.chip : .clear)
                .overlay { if selected { Capsule().strokeBorder(Ink.hairline) } }
        }
        .contentShape(Capsule())
        .onTapGesture(perform: select)
        .onHover { hover = $0 }
        .help(name)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: l.closeTab, close)
    }
}
