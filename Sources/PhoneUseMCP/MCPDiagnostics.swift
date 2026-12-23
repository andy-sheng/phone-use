import Foundation
import PhoneUseKit

/// Crash reports and logs of a device. Neither opens a preview or input session.
enum MCPDiagnosticsCommand {
    case listCrashReports(process: String?, kind: DeviceCrashReport.Kind?, limit: Int)
    case readCrashReport(String)
    case downloadCrashReport(String, destination: URL)
    case startLogs(process: String?, level: DeviceLogLevel?)
    case readLogs(String, DeviceLogQuery)
    case stopLogs(String)

    static let names: Set = ["list_crash_reports", "read_crash_report", "download_crash_report",
                             "start_device_logs", "read_device_logs", "stop_device_logs"]
    static let reportLimits = 1...100

    init(_ name: String, _ arguments: [String: Any]) throws {
        func integer(_ key: String, default value: Int, range: ClosedRange<Int>) throws -> Int {
            guard arguments[key] != nil else { return value }
            let number = try MCPCommand.number(arguments, key)
            guard number.rounded() == number, Double(range.lowerBound)...Double(range.upperBound) ~= number else {
                throw ToolFailure(message: "'\(key)' must be an integer in \(range).")
            }
            return Int(number)
        }
        func choice<T: RawRepresentable & CaseIterable>(_ key: String) throws -> T? where T.RawValue == String {
            guard let raw = try MCPCommand.string(arguments, key, optional: true) else { return nil }
            guard let value = T(rawValue: raw) else {
                throw ToolFailure(message: "'\(key)' must be one of: \(T.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            return value
        }
        func session() throws -> String {
            let id = try MCPCommand.string(arguments, "log_id")!
            guard UUID(uuidString: id) != nil else { throw ToolFailure(message: "Use the log_id returned by start_device_logs.") }
            return id
        }
        switch name {
        case "list_crash_reports":
            self = .listCrashReports(process: try MCPCommand.string(arguments, "process", optional: true), kind: try choice("kind"),
                                     limit: try integer("limit", default: 20, range: Self.reportLimits))
        case "read_crash_report":
            self = .readCrashReport(try MCPCommand.string(arguments, "report_id")!)
        case "download_crash_report":
            let destination = try MCPCommand.string(arguments, "destination")!
            guard destination.hasPrefix("/"), !destination.hasSuffix("/") else {
                throw ToolFailure(message: "'destination' must be an absolute local file path, including a filename.")
            }
            self = .downloadCrashReport(try MCPCommand.string(arguments, "report_id")!, destination: URL(fileURLWithPath: destination))
        case "start_device_logs":
            self = .startLogs(process: try MCPCommand.string(arguments, "process", optional: true), level: try choice("level"))
        case "read_device_logs":
            self = .readLogs(try session(), DeviceLogQuery(
                after: try integer("after", default: 0, range: 0...9_007_199_254_740_991),
                contains: try MCPCommand.string(arguments, "contains", optional: true), level: try choice("level"),
                limit: try integer("limit", default: 100, range: DeviceLogQuery.limits)))
        case "stop_device_logs":
            self = .stopLogs(try session())
        default: throw ToolFailure(message: "Unknown tool '\(name)'")
        }
    }

    func execute(_ device: DeviceSummary, access: MCPDiagnosticsAccess) async throws -> [String: Any] {
        var output: [String: Any] = ["device": device.udid]
        switch self {
        case .listCrashReports(let process, let kind, let limit):
            let list = try await access.list(device, process, kind, limit)
            output["reports"] = list.reports.map(Self.fields)
            output["has_more"] = list.hasMore
        case .readCrashReport(let id):
            let report = try await access.read(device, id)
            output.merge(Self.fields(report.report)) { current, _ in current }
            output["text"] = report.text
            output["truncated"] = report.truncated
        case .downloadCrashReport(let id, let destination):
            try await access.save(device, id, destination)
            output["report_id"] = id
            output["local_path"] = destination.path
        case .startLogs(let process, let level):
            let session = try await access.start(device, process, level)
            output["log_id"] = session.sessionID
            output["level"] = session.level.rawValue
            if let process = session.process { output["process"] = process }
            if session.isApp == false {
                output["note"] = "No installed app has this identifier. Only a process with exactly this name is logged."
            }
        case .readLogs(let id, let query):
            let page = try await access.page(device, id, query)
            // One line per entry keeps a page far smaller than an object per entry.
            output["lines"] = page.entries.map(Self.line)
            output["next_cursor"] = page.nextCursor
            output["has_more"] = page.hasMore
            output["dropped"] = page.dropped
            output["running"] = page.running
            if let error = page.error { output["error"] = error }
        case .stopLogs(let id):
            try await access.stop(device, id)
            output["log_id"] = id
            output["stopped"] = true
        }
        return try mcpObject(output)
    }

    private static func fields(_ report: DeviceCrashReport) -> [String: Any] {
        var fields: [String: Any] = ["report_id": report.id, "kind": report.kind.rawValue]
        fields["time"] = report.date?.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeZone(separator: .colon))
        fields["process"] = report.process
        fields["bundle_id"] = report.bundleID
        fields["version"] = report.version
        fields["killed"] = report.killed
        return fields
    }

    /// `21:30:03.250 error Shop[42] com.shop:network message`, in the Mac's time zone.
    static func line(_ entry: DeviceLogEntry) -> String {
        let time = entry.date.formatted(Date.VerbatimFormatStyle(
            format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits).\(secondFraction: .fractional(3))",
            timeZone: .current, calendar: .init(identifier: .gregorian)))
        let source = [entry.subsystem, entry.category].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ":")
        return ["\(time) \(entry.level.rawValue) \(entry.process ?? "")[\(entry.pid)]", source, entry.message]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// Test seam at the framework boundary.
struct MCPDiagnosticsAccess: Sendable {
    var list: @Sendable (DeviceSummary, String?, DeviceCrashReport.Kind?, Int) async throws -> DeviceCrashReportList = {
        try await $0.crashReports(process: $1, kind: $2, limit: $3)
    }
    var read: @Sendable (DeviceSummary, String) async throws -> DeviceCrashReportText = { try await $0.crashReport($1) }
    var save: @Sendable (DeviceSummary, String, URL) async throws -> Void = { try await $0.saveCrashReport($1, to: $2) }
    var start: @Sendable (DeviceSummary, String?, DeviceLogLevel?) async throws -> DeviceLogSession = {
        try await $0.startLogs(process: $1, level: $2)
    }
    var page: @Sendable (DeviceSummary, String, DeviceLogQuery) async throws -> DeviceLogPage = { try await $0.readLogs($1, $2) }
    var stop: @Sendable (DeviceSummary, String) async throws -> Void = { try await $0.stopLogs($1) }
}
