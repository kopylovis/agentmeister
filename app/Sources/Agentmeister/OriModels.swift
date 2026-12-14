import SwiftUI

/// Модели Ori Code: каталог OpenRouter (agentmeister --harness ori models), модель по умолчанию, недавние и цена хода.
/// Без модели Ori берет openrouter/auto, и модель под каждый запрос выбирает OpenRouter, поэтому приложение
/// без явного выбора на auto не запускает.
enum OriModels {
    struct Model: Decodable, Identifiable, Hashable {
        let id: String
        let name: String
        /// Доллары за миллион токенов. Nil у openrouter/auto: цену определит выбранная им модель.
        let input: Double?
        let output: Double?
        let context: Int?
        let free: Bool
    }

    struct Catalog: Decodable {
        let models: [Model]
        let stale: Bool?
    }

    static let auto = "openrouter/auto"
    static let defaultKey = "agent.ori.model"
    static let recentKey = "agent.ori.recentModels"

    /// Модель для новых вкладок Ori без своей: последняя выбранная. Nil, пока ни одной не выбрали.
    nonisolated static var defaultModel: String? {
        get { UserDefaults.standard.string(forKey: defaultKey).flatMap { $0.isEmpty ? nil : $0 } }
        set { UserDefaults.standard.set(newValue, forKey: defaultKey) }
    }

    nonisolated static var recent: [String] { UserDefaults.standard.stringArray(forKey: recentKey) ?? [] }

    /// Модель выбрана для вкладки: она становится моделью по умолчанию и первой в недавних (их пять).
    nonisolated static func remember(_ id: String) {
        defaultModel = id
        UserDefaults.standard.set(Array(([id] + recent.filter { $0 != id }).prefix(5)), forKey: recentKey)
    }

    /// --model из флагов запуска Ori в настройках или вкладки: он сильнее выбора в листе.
    nonisolated static func flagModel(_ flags: [String]) -> String? {
        for (i, flag) in flags.enumerated() {
            if flag.hasPrefix("--model=") { return String(flag.dropFirst(8)) }
            if flag == "--model", i + 1 < flags.count { return flags[i + 1] }
        }
        return nil
    }

    /// Примерная цена первого хода: системный промпт Ori около 11 тысяч входных токенов и тысяча выходных,
    /// без кэша. Дальше дешевле, начало промпта кэшируется. Nil, если цены нет (auto).
    static func turnCost(_ model: Model) -> Double? {
        guard let input = model.input, let output = model.output else { return nil }
        return 11_000 * input / 1_000_000 + 1_000 * output / 1_000_000
    }

    enum Tier { case free, cheap, medium, expensive, unknown }

    static func tier(_ model: Model) -> Tier {
        if model.free { return .free }
        guard let cost = turnCost(model) else { return .unknown }
        return cost < 0.02 ? .cheap : cost < 0.10 ? .medium : .expensive
    }

    static func costText(_ model: Model, _ l: L) -> String {
        if model.free { return l.t("бесплатно", "free") }
        guard let cost = turnCost(model) else { return l.t("цена не известна", "price unknown") }
        let text = cost < 0.01 ? String(format: "$%.4f", cost) : String(format: "$%.3f", cost)
        return l.t("≈ \(text) за ход", "≈ \(text) a turn")
    }

    static func color(_ tier: Tier) -> (fg: Color, bg: Color) {
        switch tier {
        case .free, .cheap: return (Ink.teal, Ink.tealChip)
        case .medium, .unknown: return (Ink.warn, Ink.warnChip)
        case .expensive: return (Ink.red, Ink.redChip)
        }
    }

    static func price(_ model: Model) -> String {
        guard let input = model.input, let output = model.output else { return "—" }
        func f(_ v: Double) -> String { v < 0.1 ? String(format: "%.3g", v) : String(format: "%.2f", v) }
        return "\(f(input)) / \(f(output))"
    }

    static func context(_ model: Model) -> String {
        guard let c = model.context else { return "—" }
        return c >= 1_000_000 ? String(format: "%gM", (Double(c) / 100_000).rounded() / 10) : "\(c / 1000)K"
    }

    /// Поиск по id и названию: все слова запроса должны найтись.
    static func matches(_ model: Model, _ query: String) -> Bool {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        let hay = (model.id + " " + model.name).lowercased()
        return words.allSatisfy { hay.contains($0) }
    }
}

/// Каталог для выбора: грузится один раз за запуск приложения (CLI держит кеш на сутки), через proxy, если он настроен.
@MainActor
final class OriCatalog: ObservableObject {
    static let shared = OriCatalog()
    @Published private(set) var models: [OriModels.Model] = []
    @Published private(set) var error: String?
    @Published private(set) var loading = false

    func load(proxied: Bool, refresh: Bool = false) {
        guard !loading, models.isEmpty || refresh else { return }
        loading = true
        error = nil
        Task.detached(priority: .userInitiated) {
            let am = "'" + LoginEnvironment.agentmeister.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let command = "\(am) --harness ori models" + (refresh ? " --refresh" : "")
            let (code, out) = TerminalTab.shell((proxied ? "\(am) proxy run --no-sandbox -- " : "") + command + " 2>/dev/null")
            let catalog = try? JSONDecoder().decode(OriModels.Catalog.self, from: Data(out.utf8))
            await MainActor.run {
                self.loading = false
                if let catalog {
                    self.models = catalog.models
                } else {
                    self.error = code == 0 ? "bad catalog" : "exit \(code)"
                }
            }
        }
    }

    func model(_ id: String?) -> OriModels.Model? { id.flatMap { id in models.first { $0.id == id } } }
}

/// Поле модели: чип с выбранной моделью (как остальные чипы-кнопки, ChipStyle) и цена хода рядом. По клику
/// поповер с поиском по каталогу.
struct OriModelField: View {
    @Binding var model: String
    let l: L
    var proxied: Bool
    @ObservedObject private var catalog = OriCatalog.shared
    @State private var open = false

    var body: some View {
        HStack(spacing: 8) {
            Button { open = true } label: {
                Label(model.isEmpty ? l.t("Выбрать модель", "Pick a model") : model, systemImage: "cpu")
                    .font(.system(size: 12, design: model.isEmpty ? .default : .monospaced))
            }
            .buttonStyle(ChipStyle(on: open))
            .foregroundStyle(model.isEmpty ? Ink.amber : Ink.text)
            .accessibilityLabel(l.t("Модель Ori Code: ", "Ori Code model: ") + (model.isEmpty ? l.t("не выбрана", "not picked") : model))
            .popover(isPresented: $open, arrowEdge: .bottom) {
                OriModelPicker(selection: $model, l: l, done: { open = false })
            }
            if let picked = catalog.model(model) {
                OriCostChip(model: picked, l: l)
            } else if model == OriModels.auto {
                OriCostChip(tier: .unknown, text: l.t("цена не известна", "price unknown"))
            }
        }
        .onAppear { catalog.load(proxied: proxied) }
    }
}

/// Цена хода чипом: бирюзовый дешево или бесплатно, янтарный средне или неизвестно, красный дорого.
struct OriCostChip: View {
    let tier: OriModels.Tier
    let text: String

    init(model: OriModels.Model, l: L) {
        tier = OriModels.tier(model)
        text = OriModels.costText(model, l)
    }

    init(tier: OriModels.Tier, text: String) {
        self.tier = tier
        self.text = text
    }

    var body: some View {
        let color = OriModels.color(tier)
        Chip(background: color.bg, foreground: color.fg) { Text(text).fixedSize() }
    }
}

/// Поповер выбора, устроен как палитра команд: поле поиска сверху (↑↓ и ↩), группы SectionCaption, строки
/// с подсветкой выбранной. Недавние сверху, затем весь каталог с инструментами: id и название, цена за миллион
/// токенов, контекст и цена хода.
struct OriModelPicker: View {
    @Binding var selection: String
    let l: L
    let done: () -> Void
    @ObservedObject private var catalog = OriCatalog.shared
    @State private var query = ""
    @State private var showFree = false
    @State private var cursor = 0
    @FocusState private var focused: Bool

    private var found: [OriModels.Model] {
        catalog.models.filter { (showFree || !$0.free || $0.id == selection) && OriModels.matches($0, query) }
    }

    /// Строки списка по порядку: недавние (только без запроса), затем найденные. По ним ходит курсор.
    private var rows: [(group: String, model: OriModels.Model)] {
        let recent = query.isEmpty ? OriModels.recent.compactMap(catalog.model) : []
        let all = l.t("Все с инструментами", "All with tools") + " · \(found.count)"
        return recent.map { (l.t("Недавние", "Recent"), $0) } + found.map { (all, $0) }
    }

    var body: some View {
        let list = rows
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.system(size: 15)).foregroundStyle(Ink.muted)
                TextField(l.t("Модель или провайдер", "Model or provider"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($focused)
                    .onSubmit { submit(list) }
                    .onKeyPress(.downArrow) { cursor = min(cursor + 1, max(0, list.count - 1)); return .handled }
                    .onKeyPress(.upArrow) { cursor = max(cursor - 1, 0); return .handled }
                    .accessibilityLabel(l.t("Поиск модели", "Search models"))
                Button { showFree.toggle() } label: { Label(l.t("бесплатные", "free"), systemImage: "gift") }
                    .buttonStyle(ChipStyle(on: showFree))
                    .help(l.t("Бесплатные модели: у них жесткие лимиты запросов", "Free models: they have strict rate limits"))
                if catalog.loading { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            Rectangle().fill(Ink.hairline).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if catalog.models.isEmpty && !catalog.loading {
                            Text(l.t("Каталог OpenRouter недоступен. Введи id модели и нажми ↩.",
                                     "The OpenRouter catalog is unavailable. Type a model id and press ↩."))
                                .font(.system(size: 12)).foregroundStyle(Ink.muted).padding(12)
                        }
                        ForEach(Array(list.enumerated()), id: \.offset) { index, item in
                            if index == 0 || list[index - 1].group != item.group {
                                SectionCaption(text: item.group)
                                    .padding(.horizontal, 12)
                                    .padding(.top, index == 0 ? 8 : 12)
                                    .padding(.bottom, 2)
                            }
                            row(item.model, selected: index == cursor)
                                .id(index)
                                .onTapGesture { pick(item.model.id) }
                                .onHover { if $0 { cursor = index } }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: cursor) { proxy.scrollTo(cursor) }
            }
            .frame(height: 360)
            Rectangle().fill(Ink.hairline).frame(height: 1)
            Text(l.t("Цена за 1M токенов вход / выход. Ход: первый ход Ori, около 11 тысяч токенов промпта и тысяча ответа, без кэша.",
                     "Price per 1M tokens in / out. A turn is Ori's first turn: about 11K prompt tokens and 1K of answer, no cache."))
                .font(.system(size: 11)).foregroundStyle(Ink.faint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .frame(width: 600)
        .onAppear { focused = true }
        .onChange(of: query) { cursor = 0 }
        .onChange(of: showFree) { cursor = 0 }
    }

    private func row(_ model: OriModels.Model, selected: Bool) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(model.id)
                    .font(.system(size: 12.5, weight: model.id == self.selection ? .semibold : .medium, design: .monospaced))
                    .foregroundStyle(selected ? Ink.strong : Ink.text)
                    .lineLimit(1).truncationMode(.middle)
                Text(model.name).font(.system(size: 11.5)).foregroundStyle(Ink.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(OriModels.price(model) + " · " + OriModels.context(model))
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint)
                .fixedSize()
            OriCostChip(model: model, l: l)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(selected ? Ink.hover : .clear))
        .contentShape(Rectangle())
        .help(model.name)
    }

    private func submit(_ list: [(group: String, model: OriModels.Model)]) {
        if list.indices.contains(cursor) {
            pick(list[cursor].model.id)
        } else if query.contains("/") {
            // своя модель по id, которой нет в каталоге: Ori сам поправит почти верный id или передаст как есть
            pick(query.trimmingCharacters(in: .whitespaces))
        }
    }

    private func pick(_ id: String) {
        selection = id
        done()
    }
}
