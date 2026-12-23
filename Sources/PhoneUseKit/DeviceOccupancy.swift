import Foundation

/// Who is driving a device besides the person at the window, such as an AI agent. Apps decide
/// what counts as occupying a device and when it ends; the shared UI only shows it.
public struct DeviceOccupant: Equatable, Sendable {
    /// The holder's own colors, as 0xRRGGBB, for a solid label in light and dark appearance.
    public struct Brand: Equatable, Sendable {
        public enum Mark: String, CaseIterable, Sendable {
            case claude, codex, cursor, antigravity, codebuddy, gemini, windsurf, vscode, zed, t3, opencode
        }

        public let mark: Mark?
        public let background: UInt32
        public let foreground: UInt32
        public let darkBackground: UInt32
        public let darkForeground: UInt32

        public init(background: UInt32, foreground: UInt32 = 0xFFFFFF,
                    darkBackground: UInt32? = nil, darkForeground: UInt32? = nil, mark: Mark? = nil) {
            self.mark = mark
            self.background = background
            self.foreground = foreground
            self.darkBackground = darkBackground ?? background
            self.darkForeground = darkForeground ?? foreground
        }
    }

    /// What the UI calls an agent that gives no name of its own.
    public static var unknownAgentName: String { L("AI Assistant") }

    /// Distinguishes holders that share a display name, such as two sessions of the same agent.
    public let holderID: String
    /// What the UI calls the holder, such as "Claude Code".
    public let name: String
    /// Where the holder runs, such as its working directory, to tell sessions apart.
    public let detail: String?
    public let since: Date
    public let lastActive: Date
    /// When the claim lapses unless the holder acts again.
    public let expires: Date?
    /// Nil shows a neutral label.
    public let brand: Brand?

    public init(holderID: String, name: String, detail: String? = nil, since: Date, lastActive: Date,
                expires: Date? = nil, brand: Brand? = nil) {
        self.brand = brand
        self.holderID = holderID
        self.name = name
        self.detail = detail
        self.since = since
        self.lastActive = lastActive
        self.expires = expires
    }
}
