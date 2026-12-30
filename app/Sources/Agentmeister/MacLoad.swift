import Foundation
import IOKit.ps

/// Заряд и загрузка этого Mac для телефона (remote/PROTOCOL.md, `load`), в целых процентах. Чего нет, того Mac не знает:
/// у настольного нет батареи, а процессор меряется между двумя замерами.
struct MacLoad: Equatable {
    var cpu: Int?
    /// Занятая память, как «Используется» в Мониторинге системы.
    var ram: Int?
    /// Занятое место на диске, как его считает Finder: то, что macOS освободит сама, свободно.
    var ssd: Int?
    var battery: Int?
    /// Mac с батареей включен в сеть.
    var power: Bool?

    var json: [String: Any] {
        var out: [String: Any] = [:]
        if let cpu { out["cpu"] = cpu }
        if let ram { out["ram"] = ram }
        if let ssd { out["ssd"] = ssd }
        if let battery { out["battery"] = battery }
        if let power { out["power"] = power }
        return out
    }

    /// Процессор прыгает на пункт-другой все время: из-за этого телефон не будим.
    static let cpuStep = 3

    func differs(from old: MacLoad) -> Bool {
        if let cpu, let was = old.cpu, abs(cpu - was) < Self.cpuStep {
            var same = self
            same.cpu = was
            return same != old
        }
        return self != old
    }

    static func percent(_ part: Double, of whole: Double) -> Int? {
        guard whole > 0, part.isFinite else { return nil }
        return Int((min(max(part / whole, 0), 1) * 100).rounded())
    }
}

/// Меряет [MacLoad], пока его спрашивают. Замеры дешевые, кроме места на диске: оно считается в фоне раз в минуту.
@MainActor
final class MacLoadMeter {
    struct Ticks: Equatable {
        var busy: Double
        var total: Double
    }

    static let shared = MacLoadMeter()
    /// CPU показываем средним за столько секунд: пик в одну секунду ни о чем не говорит.
    static let window: TimeInterval = 15
    /// Прежние замеры старше этого уже про другое время.
    static let stale: TimeInterval = 60
    private static let diskEvery: TimeInterval = 60

    private var samples: [(at: TimeInterval, ticks: Ticks)] = []
    private var disk: Int?
    private var diskAt: TimeInterval?

    func read(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> MacLoad {
        if diskAt.map({ now - $0 >= Self.diskEvery }) ?? true {
            diskAt = now
            Task.detached(priority: .utility) {
                let used = Self.diskUsed()
                await MainActor.run { self.disk = used ?? self.disk }
            }
        }
        let battery = Self.battery()
        return MacLoad(cpu: Self.ticks().flatMap { cpu($0, at: now) }, ram: Self.memoryUsed(), ssd: disk, battery: battery?.percent, power: battery?.power)
    }

    /// Доля занятого процессора с самого раннего замера в окне. nil: сравнивать еще не с чем.
    func cpu(_ ticks: Ticks, at now: TimeInterval) -> Int? {
        if let last = samples.last, now - last.at > Self.stale || ticks.total < last.ticks.total { samples = [] }
        samples.append((now, ticks))
        while samples.count > 2, now - samples[1].at >= Self.window { samples.removeFirst() }
        guard let first = samples.first, samples.count > 1 else { return nil }
        return MacLoad.percent(ticks.busy - first.ticks.busy, of: ticks.total - first.ticks.total)
    }

    private static func ticks() -> Ticks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let done = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard done == KERN_SUCCESS else { return nil }
        let t = info.cpu_ticks
        let busy = Double(t.0) + Double(t.1) + Double(t.3)
        return Ticks(busy: busy, total: busy + Double(t.2))
    }

    /// Порт берем один раз: каждый mach_host_self добавляет ссылку на него.
    private static let host = mach_host_self()

    private static func memoryUsed() -> Int? {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let done = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        guard done == KERN_SUCCESS else { return nil }
        let app = max(0, Double(info.internal_page_count) - Double(info.purgeable_count))
        let pages = app + Double(info.wire_count) + Double(info.compressor_page_count)
        return MacLoad.percent(pages * Double(getpagesize()), of: Double(ProcessInfo.processInfo.physicalMemory))
    }

    private nonisolated static func diskUsed() -> Int? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: keys),
              let total = v.volumeTotalCapacity, let free = v.volumeAvailableCapacityForImportantUsage, free > 0 else { return nil }
        return MacLoad.percent(Double(total) - Double(free), of: Double(total))
    }

    private static func battery() -> (percent: Int, power: Bool)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType, d[kIOPSIsPresentKey] as? Bool != false,
                  let now = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int,
                  let percent = MacLoad.percent(Double(now), of: Double(max)) else { continue }
            return (percent, d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
        }
        return nil
    }
}
