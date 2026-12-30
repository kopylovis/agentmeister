import Foundation
import Testing
@testable import Agentmeister

@MainActor
@Test func cpuIsTheAverageOfTheLastSeconds() {
    let meter = MacLoadMeter()
    func ticks(_ busy: Double, _ total: Double) -> MacLoadMeter.Ticks { .init(busy: busy, total: total) }
    #expect(meter.cpu(ticks(1000, 5000), at: 0) == nil)  // сравнивать не с чем
    #expect(meter.cpu(ticks(1010, 5100), at: 6) == 10)
    #expect(meter.cpu(ticks(1100, 5200), at: 12) == 50)
    // самый ранний замер вышел из окна
    #expect(meter.cpu(ticks(1200, 5300), at: 18) == 67)
    #expect(meter.cpu(ticks(1200, 5400), at: 24) == 63)
    // Mac спал или телефон уходил: прежние замеры не в счет
    #expect(meter.cpu(ticks(1300, 9000), at: 200) == nil)
    // счетчик ядра перешел через край
    #expect(meter.cpu(ticks(5, 20), at: 206) == nil)
    #expect(meter.cpu(ticks(10, 30), at: 212) == 50)
}

@Test func smallCpuChangesAreNotSent() {
    let load = MacLoad(cpu: 34, ram: 60, ssd: 50, battery: 82, power: false)
    var next = load
    next.cpu = 36
    #expect(!next.differs(from: load))
    next.battery = 81
    #expect(next.differs(from: load))
    next = load
    next.cpu = 37
    #expect(next.differs(from: load))
    next.cpu = nil
    #expect(next.differs(from: load))
}

@Test func percentStaysInRange() {
    #expect(MacLoad.percent(1, of: 3) == 33 && MacLoad.percent(5, of: 4) == 100 && MacLoad.percent(-1, of: 4) == 0 && MacLoad.percent(1, of: 0) == nil)
}

/// Настоящие замеры этого Mac: память и диск есть у любого.
@MainActor
@Test func thisMacIsMeasured() async throws {
    let meter = MacLoadMeter()
    #expect(meter.read().cpu == nil)
    try await Task.sleep(for: .seconds(1))
    let load = meter.read()
    let ram = try #require(load.ram), ssd = try #require(load.ssd), cpu = try #require(load.cpu)
    #expect((1...100).contains(ram) && (1...100).contains(ssd) && (0...100).contains(cpu))
    #expect((load.battery == nil) == (load.power == nil))
}
