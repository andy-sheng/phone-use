import Foundation

/// Severity of a log line, least severe first. Only Android has warnings, and it has no notices.
public enum DeviceLogLevel: String, Codable, Sendable, CaseIterable {
    case debug, info, notice, warning, error, fault
}

public struct DeviceLogEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: Int { cursor }
    public let cursor: Int
    /// Seconds since 1970.
    public let timestamp: Double
    public let level: DeviceLogLevel
    /// Nil on Android, unless the log was limited to one app.
    public let process: String?
    public let pid: Int
    /// The os_log subsystem (iOS).
    public let subsystem: String?
    /// The os_log category (iOS) or the tag (Android).
    public let category: String?
    public let message: String

    public init(cursor: Int, timestamp: Double, level: DeviceLogLevel, process: String? = nil, pid: Int,
                subsystem: String? = nil, category: String? = nil, message: String) {
        self.cursor = cursor
        self.timestamp = timestamp
        self.level = level
        self.process = process
        self.pid = pid
        self.subsystem = subsystem
        self.category = category
        self.message = message
    }

    public var date: Date { Date(timeIntervalSince1970: timestamp) }
}

/// A log the daemon buffers from the moment it starts until it is stopped, the device disconnects,
/// or nobody has read it for ten minutes.
public struct DeviceLogSession: Codable, Sendable, Equatable {
    public let sessionID: String
    public let level: DeviceLogLevel
    /// The process name being logged, when limited to one.
    public let process: String?
    /// False when no installed app has the requested name, so only a process called that is logged.
    public let isApp: Bool?

    public init(sessionID: String, level: DeviceLogLevel, process: String? = nil, isApp: Bool? = nil) {
        self.sessionID = sessionID
        self.level = level
        self.process = process
        self.isApp = isApp
    }
}

public struct DeviceLogPage: Codable, Sendable, Equatable {
    public let entries: [DeviceLogEntry]
    /// Pass this back to continue. It also moves past entries the filters left out.
    public let nextCursor: Int
    public let hasMore: Bool
    /// Entries after the requested cursor that were evicted before this read.
    public let dropped: Int
    /// False after the device ended the stream; `error` then says why.
    public let running: Bool
    public let error: String?

    public init(entries: [DeviceLogEntry], nextCursor: Int, hasMore: Bool = false, dropped: Int = 0,
                running: Bool = true, error: String? = nil) {
        self.entries = entries
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.dropped = dropped
        self.running = running
        self.error = error
    }
}

/// Which lines of a buffered log to return.
public struct DeviceLogQuery: Sendable, Equatable {
    public static let limits = 1...500

    public var after: Int
    /// Matches the message, process, subsystem or category, ignoring case.
    public var contains: String?
    public var level: DeviceLogLevel?
    public var limit: Int

    public init(after: Int = 0, contains: String? = nil, level: DeviceLogLevel? = nil, limit: Int = 100) {
        self.after = after
        self.contains = contains
        self.level = level
        self.limit = limit
    }
}

extension DeviceSummary {
    /// Starts buffering the device's log; nothing logged earlier is included. `level` is the least
    /// severe level kept. By default that is everything on Android and notices on iOS, where a lower
    /// level makes every process on the device emit debug lines.
    public func startLogs(process: String? = nil, level: DeviceLogLevel? = nil) async throws -> DeviceLogSession {
        try requireDiagnostics()
        return try await DaemonClient.withClient { try await $0.startLogs(udid, process: process, level: level) }
    }

    public func readLogs(_ sessionID: String, _ query: DeviceLogQuery = DeviceLogQuery()) async throws -> DeviceLogPage {
        try await DaemonClient.withClient { try await $0.readLogs(udid, sessionID: sessionID, query) }
    }

    public func stopLogs(_ sessionID: String) async throws {
        try await DaemonClient.withClient { try await $0.stopLogs(udid, sessionID: sessionID) }
    }
}
