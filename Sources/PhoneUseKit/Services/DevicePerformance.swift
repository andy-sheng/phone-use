import Foundation

/// One look at how loaded a device is: CPU, memory, frame rate, battery, thermal state and its
/// busiest processes. Anything a platform does not report is nil.
///
/// Android is sampled over ADB across about a second. A physical iPhone or iPad streams
/// Instruments counters while it is being asked. A simulator is measured from its processes on
/// this Mac, so `scope` is `.simulator` and memory has no total.
public struct DevicePerformance: Codable, Sendable, Equatable {
    public enum Scope: String, Codable, Sendable {
        /// The whole device.
        case device
        /// An iOS simulator's processes on this Mac; CPU is a share of the Mac.
        case simulator
    }

    public struct CPU: Codable, Sendable, Equatable {
        /// Percent of all cores, 0–100.
        public let usage: Double
        /// Percent of each core, when reported.
        public let cores: [Double]

        public init(usage: Double, cores: [Double] = []) {
            self.usage = usage
            self.cores = cores
        }
    }

    public struct Memory: Codable, Sendable, Equatable {
        /// Physical memory in bytes; nil for a simulator, which shares the Mac's.
        public let total: Int64?
        public let used: Int64

        public init(total: Int64?, used: Int64) {
            self.total = total
            self.used = used
        }

        public var fraction: Double? {
            guard let total, total > 0 else { return nil }
            return min(max(Double(used) / Double(total), 0), 1)
        }
    }

    public struct FrameRate: Codable, Sendable, Equatable {
        public enum Scope: String, Codable, Sendable {
            /// Everything Core Animation drew on the display (iOS).
            case display
            /// Frames the foreground app's UI rendered (Android HWUI; not SurfaceView or games).
            case app
        }

        /// Frames per second; 0 while nothing on screen changes.
        public let value: Double
        public let scope: Scope
        /// Percent of the app's frames that were janky during the sample (Android).
        public let jank: Double?

        public init(value: Double, scope: Scope, jank: Double? = nil) {
            self.value = value
            self.scope = scope
            self.jank = jank
        }
    }

    public struct Battery: Codable, Sendable, Equatable {
        /// Percent, 0–100.
        public let level: Int
        public let charging: Bool?
        public let full: Bool?
        public let externalPower: Bool?
        /// Degrees Celsius.
        public let temperature: Double?
        /// Volts.
        public let voltage: Double?
        /// Amperes; negative while the battery discharges.
        public let current: Double?

        public init(level: Int, charging: Bool? = nil, full: Bool? = nil, externalPower: Bool? = nil,
                    temperature: Double? = nil, voltage: Double? = nil, current: Double? = nil) {
            self.level = level
            self.charging = charging
            self.full = full
            self.externalPower = externalPower
            self.temperature = temperature
            self.voltage = voltage
            self.current = current
        }

        /// Watts drawn from (negative) or into the battery, when both are known.
        public var power: Double? {
            guard let voltage, let current else { return nil }
            return voltage * current
        }
    }

    public struct Thermal: Codable, Sendable, Equatable {
        public struct Temperature: Codable, Sendable, Equatable {
            public let name: String
            /// Degrees Celsius.
            public let value: Double
        }

        /// Android's thermal status: none, light, moderate, severe, critical, emergency or shutdown.
        public let state: String?
        public let temperatures: [Temperature]
    }

    public struct Process: Codable, Sendable, Equatable, Identifiable {
        public var id: Int { pid ?? name.hashValue }
        public let pid: Int?
        public let name: String
        /// Percent of one core, so multithreaded work can exceed 100.
        public let cpu: Double?
        /// Bytes: physical footprint on iOS and simulators, resident size on Android.
        public let memory: Int64?

        public init(pid: Int?, name: String, cpu: Double?, memory: Int64?) {
            self.pid = pid
            self.name = name
            self.cpu = cpu
            self.memory = memory
        }
    }

    /// Seconds since 1970 when the sample was taken.
    public let timestamp: Double
    /// Nil or `.device` for a physical device or Android emulator.
    public let scope: Scope?
    public let cpu: CPU?
    public let memory: Memory?
    /// GPU utilization percent (iOS).
    public let gpuUsage: Double?
    public let frameRate: FrameRate?
    public let battery: Battery?
    public let thermal: Thermal?
    /// The app in front (Android).
    public let foreground: Process?
    /// The busiest processes, by CPU.
    public let processes: [Process]

    public init(timestamp: Double, scope: Scope? = nil, cpu: CPU? = nil, memory: Memory? = nil,
                gpuUsage: Double? = nil, frameRate: FrameRate? = nil, battery: Battery? = nil,
                thermal: Thermal? = nil, foreground: Process? = nil, processes: [Process] = []) {
        self.timestamp = timestamp
        self.scope = scope
        self.cpu = cpu
        self.memory = memory
        self.gpuUsage = gpuUsage
        self.frameRate = frameRate
        self.battery = battery
        self.thermal = thermal
        self.foreground = foreground
        self.processes = processes
    }

    public var date: Date { Date(timeIntervalSince1970: timestamp) }
}

extension DeviceSummary {
    /// Whether `performance()` can sample this device now.
    public var canSamplePerformance: Bool { isReady && !isHibernated }

    /// Takes one performance sample. Android takes about a second, a simulator half a second; a
    /// physical iPhone or iPad answers at once after its first sample, about two seconds.
    public func performance() async throws -> DevicePerformance {
        guard canSamplePerformance else {
            throw DeviceHubError.deviceNotReady(L("\(name) is not ready (\(state.rawValue))"))
        }
        if isSimulator {
            return try await SimulatorPerformance.sample(deviceIdentifier)
        }
        return try await DaemonClient.withClient { try await $0.devicePerformance(udid) }
    }
}
