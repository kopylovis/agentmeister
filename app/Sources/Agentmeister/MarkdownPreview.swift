import SwiftUI

/// Превью Markdown справа от текста в окне правки ввода (⌘E): заголовки, абзацы, списки, цитаты, блоки кода,
/// черта. Строчное оформление (жирный, курсив, `код`, ссылки) рисует сам Text из AttributedString.
struct MarkdownPreview: View {
    let text: String
    let l: L
    @Environment(\.textOrigin) private var origin
    /// Разобранный текст. Nil, пока первый разбор не закончился.
    @State private var parsed: [Block]?

    struct Block: Equatable {
        enum Kind: Equatable {
            case paragraph, heading(Int), code, quote, rule
            /// Пункт списка: номер у нумерованного, nil у маркированного, и вложенность.
            case item(Int?, depth: Int)
        }
        var kind: Kind
        var content: AttributedString
    }

    /// Больше этого превью не строим: оно отставало бы от набора.
    static let limit = 100_000

    var body: some View {
        ScrollView {
            // лениво: тысяча строк JSON это тысяча блоков, и все сразу они рисовались бы пару секунд
            LazyVStack(alignment: .leading, spacing: 10) {
                if text.utf16.count > Self.limit {
                    Text(l.t("Текст слишком длинный для превью", "The text is too long for a preview"))
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                } else {
                    ForEach(Array((parsed ?? []).enumerated()), id: \.offset) { view($0.element) }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            // во вставке ссылка бывает из чужого текста
            .environment(\.openURL, origin.action)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .foregroundStyle(Ink.text)
        // во время набора ждем паузы, прежний вид остается
        .task(id: text) {
            guard text.utf16.count <= Self.limit else { return }
            if parsed != nil { try? await Task.sleep(for: .milliseconds(150)) }
            if let blocks = await Parser.shared.blocks(text), !Task.isCancelled { parsed = blocks }
        }
    }

    /// Разбор не на главном потоке: на нем стоят терминалы и ответы телефону. И по одному: пока идет долгий, набранное за
    /// это время ждет, а устаревшее не разбирается вовсе.
    private actor Parser {
        static let shared = Parser()
        func blocks(_ text: String) -> [Block]? { Task.isCancelled ? nil : MarkdownPreview.blocks(text) }
    }

    @ViewBuilder private func view(_ block: Block) -> some View {
        switch block.kind {
        case .heading(let level):
            Text(block.content)
                .font(.system(size: [22, 18, 16, 15, 14, 13][min(max(level, 1), 6) - 1], weight: .semibold))
                .padding(.top, 4)
        case .paragraph:
            Text(block.content).font(.system(size: 13))
        case .code:
            Text(block.content)
                .font(.system(size: 12, design: .monospaced))
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Ink.chip))
        case .quote:
            HStack(alignment: .top, spacing: 10) {
                Rectangle().fill(Ink.faint).frame(width: 3)
                Text(block.content).font(.system(size: 13)).foregroundStyle(Ink.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .rule:
            Divider()
        case .item(let number, let depth):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(number.map { "\($0)." } ?? "•").font(.system(size: 13).monospacedDigit()).foregroundStyle(Ink.muted)
                Text(block.content).font(.system(size: 13))
            }
            .padding(.leading, CGFloat(depth) * 16)
        }
    }

    /// Блоки текста по разметке AttributedString: подряд идущие куски одного абзаца, заголовка или пункта собираются
    /// в один блок.
    nonisolated static func blocks(_ text: String) -> [Block] {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: fencingData(text), options: options) else {
            return [Block(kind: .paragraph, content: AttributedString(text))]
        }
        var out: [Block] = []
        var last: Int?
        for run in parsed.runs {
            let intent = run.presentationIntent
            let identity = intent?.components.first?.identity
            let piece = AttributedString(parsed[run.range])
            if let identity, identity == last, !out.isEmpty {
                out[out.count - 1].content.append(piece)
            } else {
                out.append(Block(kind: kind(intent), content: piece))
                last = identity
            }
        }
        // у блока кода последний перевод строки дал бы пустую строку внизу, а цвета те же, что в поле
        for index in out.indices where out[index].kind == .code {
            var code = String(out[index].content.characters)
            while code.hasSuffix("\n") { code.removeLast() }
            out[index].content = highlighted(code)
        }
        return out
    }

    /// JSON и XML, вставленные без ```, Markdown склеил бы в абзац: такие блоки превью оборачивает в ``` само.
    /// Блок начинается строкой с { [ или < и кончается там, где его находит TextFormat.
    nonisolated static func fencingData(_ text: String) -> String {
        let ns = text as NSString
        var finder = BlockFinder(text)
        var out = ""
        var index = 0
        var inFence = false
        while index < ns.length {
            let line = ns.lineRange(for: NSRange(location: index, length: 0))
            let content = ns.substring(with: line)
            let trimmed = content.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { inFence.toggle() }
            let lead = content.utf16.count - content.drop(while: { $0 == " " || $0 == "\t" }).utf16.count
            let start = line.location + lead
            if !inFence, let first = trimmed.first, "{[<".contains(first) {
                let kind: TextFormat.Kind = first == "<" ? .xml : .json
                // за блоком на строке что-то есть, как в «[1] смотри доку»: это обычный текст. Дальше идем с новой строки,
                // иначе та же строка нашлась бы снова, и так без конца
                if finder.steps > 0, let end = finder.end(from: start, kind: kind), let next = Self.nextLine(ns, after: end) {
                    if !out.isEmpty, !out.hasSuffix("\n") { out += "\n" }
                    out += "```" + (kind == .json ? "json" : "xml") + "\n"
                        + ns.substring(with: NSRange(location: start, length: end - start)) + "\n```\n"
                    index = next
                    continue
                }
            }
            out += content
            index = NSMaxRange(line)
        }
        return out
    }

    /// Начало строки после той, где кончился блок. Nil, если до конца строки осталось что-то кроме пробелов.
    nonisolated private static func nextLine(_ ns: NSString, after end: Int) -> Int? {
        guard end < ns.length else { return end }
        let next = NSMaxRange(ns.lineRange(for: NSRange(location: end, length: 0)))
        let rest = ns.substring(with: NSRange(location: end, length: next - end))
        return rest.allSatisfy(\.isWhitespace) ? next : nil
    }

    /// Код с цветами подсветки поля: ключи, строки, значения, теги.
    nonisolated static func highlighted(_ code: String) -> AttributedString {
        var out = AttributedString(code)
        for (range, kind) in InputHighlight.tokens(in: code) {
            guard let r = Range(range, in: out) else { continue }
            out[r].foregroundColor = Color(nsColor: InputHighlight.color(kind))
        }
        return out
    }

    /// Вид блока по разметке. Компоненты идут изнутри наружу: у пункта списка следующий компонент это его список.
    nonisolated private static func kind(_ intent: PresentationIntent?) -> Block.Kind {
        guard let components = intent?.components else { return .paragraph }
        let lists = components.filter {
            switch $0.kind {
            case .orderedList, .unorderedList: return true
            default: return false
            }
        }.count
        for (index, component) in components.enumerated() {
            switch component.kind {
            case .header(let level): return .heading(level)
            case .codeBlock: return .code
            case .thematicBreak: return .rule
            case .blockQuote: return .quote
            case .listItem(let ordinal):
                var ordered = false
                if index + 1 < components.count, case .orderedList = components[index + 1].kind { ordered = true }
                return .item(ordered ? ordinal : nil, depth: max(lists - 1, 0))
            default: continue
            }
        }
        return .paragraph
    }
}
