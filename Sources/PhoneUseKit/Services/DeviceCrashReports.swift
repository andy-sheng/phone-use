import Foundation

/// A report a device keeps about a crash, hang, memory kill or excessive resource use.
///
/// A physical iPhone or iPad serves its own, a simulator's are among this Mac's, and Android keeps
/// them in DropBox. When the vendor turned that off, only the crash log buffer remains there.
public struct DeviceCrashReport: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case crash
        /// An unresponsive app or a watchdog; an ANR on Android.
        case hang
        /// The system ran low on memory and ended processes (iOS).
        case memory
        /// Too much CPU time, disk writes or wakeups, or another exceeded limit (iOS).
        case resource
        /// The kernel panicked or the device was forced to restart.
        case panic
        /// Metrics, stackshots and faults a process survived. Left out unless asked for.
        case other
    }

    public let id: String
    public let kind: Kind
    /// Seconds since 1970, when the report has a readable time.
    public let timestamp: Double?
    public let process: String?
    public let bundleID: String?
    /// The app's version, with its build in parentheses.
    public let version: String?
    /// Up to ten processes a memory report ended; with a process filter, the matching ones.
    public let killed: [String]?

    public init(id: String, kind: Kind, timestamp: Double? = nil, process: String? = nil, bundleID: String? = nil,
                version: String? = nil, killed: [String]? = nil) {
        self.id = id
        self.kind = kind
        self.timestamp = timestamp
        self.process = process
        self.bundleID = bundleID
        self.version = version
        self.killed = killed
    }

    public var date: Date? { timestamp.map(Date.init(timeIntervalSince1970:)) }
}

public struct DeviceCrashReportList: Codable, Sendable, Equatable {
    /// Newest first.
    public let reports: [DeviceCrashReport]
    public let hasMore: Bool

    public init(reports: [DeviceCrashReport], hasMore: Bool) {
        self.reports = reports
        self.hasMore = hasMore
    }
}

public struct DeviceCrashReportText: Codable, Sendable, Equatable {
    public let report: DeviceCrashReport
    /// The reason and the crashed thread for a crash, a summary for other kinds, or the raw text.
    public let text: String
    /// Whether `text` was cut. The saved report is always complete.
    public let truncated: Bool

    public init(report: DeviceCrashReport, text: String, truncated: Bool) {
        self.report = report
        self.text = text
        self.truncated = truncated
    }
}

extension DeviceSummary {
    /// The newest reports. `process` is a bundle identifier, which includes the app's extensions, an
    /// Android package, or the name of an iOS process.
    public func crashReports(process: String? = nil, kind: DeviceCrashReport.Kind? = nil,
                             limit: Int = 20) async throws -> DeviceCrashReportList {
        try requireDiagnostics()
        return try await DaemonClient.withClient {
            try await $0.crashReports(udid, process: process, kind: kind, limit: limit)
        }
    }

    public func crashReport(_ id: String) async throws -> DeviceCrashReportText {
        try requireDiagnostics()
        return try await DaemonClient.withClient { try await $0.crashReport(udid, id: id) }
    }

    /// Saves the original report to a new file, for symbolication with the app's dSYM.
    public func saveCrashReport(_ id: String, to destination: URL) async throws {
        try requireDiagnostics()
        try await DaemonClient.withClient { try await $0.saveCrashReport(udid, id: id, to: destination) }
    }

    func requireDiagnostics() throws {
        guard isReady, !isHibernated else {
            throw DeviceHubError.deviceNotReady(L("\(name) is not ready (\(state.rawValue))"))
        }
    }
}
