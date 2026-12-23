import Testing
@testable import Agentmeister

/// Там, где запятая разделяет тысячи, "1,000" это тысяча гигабайт. Остальные запятые и точки десятичные.
@Test func trafficLimitReadsThousands() {
    let gb: Int64 = 1_000_000_000
    #expect(TrafficRoute.limit("1,000", commaGroups: true) == 1000 * gb)
    #expect(TrafficRoute.limit("12,500.5", commaGroups: true) == 12_500 * gb + gb / 2)
    #expect(TrafficRoute.limit("1,000,000", commaGroups: true) == 1_000_000 * gb)
    for groups in [true, false] {
        #expect(TrafficRoute.limit("1.5", commaGroups: groups) == 3 * gb / 2)
        #expect(TrafficRoute.limit("1,5", commaGroups: groups) == 3 * gb / 2)
        #expect(TrafficRoute.limit("0,500", commaGroups: groups) == gb / 2)
        #expect(TrafficRoute.limit(" 10 ", commaGroups: groups) == 10 * gb)
        // пробел обычный, неразрывный и узкий: так число пишет и сама macOS на русском
        for space in [" ", "\u{a0}", "\u{202f}"] {
            #expect(TrafficRoute.limit("1\(space)000", commaGroups: groups) == 1000 * gb)
            #expect(TrafficRoute.limit("12\(space)500,5", commaGroups: groups) == 12_500 * gb + gb / 2)
        }
        for bad in ["", "abc", "0", "-1", "nan", "inf", "1,00,000", "2000000", "1 00", "10 5", "1 000 00"] {
            #expect(TrafficRoute.limit(bad, commaGroups: groups) == nil, "\(bad)")
        }
    }
    // в русском и в английском с регионом "Россия" запятая десятичная, и поле само подставляет ее в число
    #expect(TrafficRoute.limit("1,234", commaGroups: false) == 1_234_000_000)
}
