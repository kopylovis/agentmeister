import Foundation

/// Строка адреса браузера, как в Chrome: адрес открывается, остальное уходит в поиск Google.
enum BrowserAddress {
    /// Кнопки пустой вкладки. Такие же на стартовой странице браузера в телефоне.
    static let checks: [(title: String, icon: String, url: URL)] = [
        ("IP", "network", URL(string: "https://browserleaks.com/ip")!),
        ("WebRTC", "video", URL(string: "https://browserleaks.com/webrtc")!),
    ]

    /// Пустая строка и схема не из сети (ftp://, file://) дают nil. "?" в начале всегда значит поиск.
    static func url(_ text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if t.hasPrefix("?") { return search(String(t.dropFirst())) }
        if let scheme = t.range(of: "://"), t[..<scheme.lowerBound].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }) {
            let host = host(of: t[scheme.upperBound...])
            if host.contains(where: \.isWhitespace) { return search(t) }
            guard ["http", "https"].contains(t[..<scheme.lowerBound].lowercased()), let url = URL(string: t), url.host()?.isEmpty == false else { return nil }
            return url
        }
        guard isAddress(t), let url = URL(string: "https://" + t), url.host() != nil else { return search(t) }
        return url
    }

    static func search(_ query: String) -> URL? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // + и & в запросе значат сами себя, поэтому кодируется все, кроме букв, цифр и -._~
        guard !q.isEmpty, let encoded = q.addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
        return URL(string: "https://www.google.com/search?q=" + encoded)
    }

    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    /// Имена файлов похожи на домены, но таких доменных зон нет: main.swift и node.js ищут.
    private static let files: Set<String> = [
        "c", "cpp", "css", "csv", "gif", "go", "gradle", "h", "html", "java", "jpeg", "jpg", "js", "json", "jsx", "kt", "kts", "lock", "log",
        "pdf", "php", "plist", "png", "rb", "scss", "sql", "svg", "swift", "toml", "ts", "tsx", "txt", "xml", "yaml", "yml",
    ]

    private static func host(of rest: Substring) -> Substring { rest.prefix { !"/?#".contains($0) } }

    /// Адрес без схемы: домен с зоной, IP, localhost, имя с портом (nas:5000) или с косой чертой (nas/).
    private static func isAddress(_ t: String) -> Bool {
        let authority = host(of: t[...])
        let path = t[authority.endIndex...]
        guard !authority.isEmpty, !authority.contains(where: \.isWhitespace), !authority.contains("@") else { return false }
        if authority.hasPrefix("[") { return URL(string: "https://" + authority)?.host()?.contains(":") == true }
        let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return false }
        if parts.count == 2, UInt16(parts[1]) == nil { return false }
        let labels = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard let zone = labels.last, labels.allSatisfy({ label in
            !label.isEmpty && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }) else { return false }
        if labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) { return labels.count == 4 && labels.allSatisfy { UInt8($0) != nil } }
        if labels.count == 1 { return parts.count == 2 || zone.lowercased() == "localhost" || path == "/" }
        if parts.count == 1, path.isEmpty, files.contains(zone.lowercased()) { return false }
        return zone.count >= 2 && (zone.allSatisfy(\.isLetter) || zone.lowercased().hasPrefix("xn--"))
    }
}
