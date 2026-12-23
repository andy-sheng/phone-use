import Darwin
import Foundation

/// Measures an iOS simulator from the processes its `launchd_sim` runs on this Mac: their CPU over
/// half a second and their physical footprint. A simulator has no battery, thermal sensors or
/// memory of its own.
enum SimulatorPerformance {
    struct ProcessSample: Equatable, Sendable {
        let pid: Int32
        let name: String
        /// User and system CPU time in nanoseconds.
        let cpuTime: UInt64
        /// Physical footprint in bytes, as Activity Monitor's Memory column.
        let footprint: UInt64
    }

    static let window: Duration = .milliseconds(500)
    static let processLimit = 8

    static func sample(_ identifier: String) async throws -> DevicePerformance {
        let before = try processes(of: identifier)
        let started = ContinuousClock.now
        try await Task.sleep(for: window)
        let after = try processes(of: identifier)
        let elapsed = started.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return summarize(before: before, after: after, elapsed: seconds,
                         cores: ProcessInfo.processInfo.activeProcessorCount)
    }

    /// CPU is the change in each process's CPU time; a process that started during the window
    /// has no CPU figure, and one that ended is left out.
    static func summarize(before: [ProcessSample], after: [ProcessSample], elapsed: Double, cores: Int,
                          timestamp: Date = Date()) -> DevicePerformance {
        let earlier = Dictionary(before.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var total = 0.0
        let rows = after.map { process -> DevicePerformance.Process in
            var cpu: Double?
            if elapsed > 0, let previous = earlier[process.pid], previous.name == process.name,
               process.cpuTime >= previous.cpuTime {
                let percent = Double(process.cpuTime - previous.cpuTime) / 1e9 / elapsed * 100
                total += percent
                cpu = (percent * 10).rounded() / 10
            }
            return DevicePerformance.Process(pid: Int(process.pid), name: process.name, cpu: cpu,
                                             memory: Int64(clamping: process.footprint))
        }
        let busiest = rows.sorted {
            ($0.cpu ?? -1, $0.memory ?? 0) > ($1.cpu ?? -1, $1.memory ?? 0)
        }
        let footprint = after.reduce(UInt64(0)) { $0 &+ $1.footprint }
        let usage = min(max(total / Double(max(cores, 1)), 0), 100)
        return DevicePerformance(timestamp: timestamp.timeIntervalSince1970, scope: .simulator,
                                 cpu: .init(usage: (usage * 10).rounded() / 10),
                                 memory: .init(total: nil, used: Int64(clamping: footprint)),
                                 processes: Array(busiest.prefix(processLimit)))
    }

    /// `launchd_sim` for the simulator and everything below it.
    static func processes(of identifier: String) throws -> [ProcessSample] {
        let table = processTable()
        let marker = "/Devices/\(identifier)/"
        guard let root = table.first(where: { $0.name == "launchd_sim" && arguments($0.pid).contains(marker) }) else {
            throw DeviceHubError.deviceNotReady(L("The simulator \(identifier) is not running"))
        }
        let members = descendants(of: root.pid, in: table.map { ($0.pid, $0.parent) })
        let timebase = Self.timebase
        return table.filter { members.contains($0.pid) }.compactMap { entry in
            guard let usage = resourceUsage(entry.pid) else { return nil }
            // rusage reports CPU time in Mach ticks, which are not nanoseconds on Apple silicon.
            let product = usage.ticks.multipliedFullWidth(by: UInt64(timebase.numer))
            let nanoseconds = UInt64(max(timebase.denom, 1)).dividingFullWidth(product).quotient
            return ProcessSample(pid: entry.pid, name: entry.name, cpuTime: nanoseconds, footprint: usage.footprint)
        }
    }

    static func descendants(of root: Int32, in pairs: [(pid: Int32, parent: Int32)]) -> Set<Int32> {
        var children: [Int32: [Int32]] = [:]
        for pair in pairs where pair.pid != pair.parent {
            children[pair.parent, default: []].append(pair.pid)
        }
        var members: Set<Int32> = [root]
        var queue = [root]
        while let next = queue.popLast() {
            for child in children[next] ?? [] where members.insert(child).inserted {
                queue.append(child)
            }
        }
        return members
    }

    // MARK: libproc

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private struct ProcessEntry {
        let pid: Int32
        let parent: Int32
        let name: String
    }

    private static func processTable() -> [ProcessEntry] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = pids.withUnsafeMutableBufferPointer {
            proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size))
        }
        guard count > 0 else { return [] }
        return pids.prefix(Int(count)).compactMap { pid in
            guard pid > 0 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXCOMLEN) + 1)
            let length = proc_name(pid, &buffer, UInt32(buffer.count))
            let name = length > 0 ? String(cString: buffer) : withUnsafeBytes(of: info.pbi_comm) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            return ProcessEntry(pid: pid, parent: Int32(bitPattern: info.pbi_ppid), name: name)
        }
    }

    /// The process's executable path and arguments, NUL-separated.
    private static func arguments(_ pid: Int32) -> String {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return "" }
        return String(decoding: buffer.prefix(size), as: UTF8.self)
    }

    /// CPU time in Mach ticks and the physical footprint.
    private static func resourceUsage(_ pid: Int32) -> (ticks: UInt64, footprint: UInt64)? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        guard result == 0 else { return nil }
        return (info.ri_user_time &+ info.ri_system_time, info.ri_phys_footprint)
    }
}
