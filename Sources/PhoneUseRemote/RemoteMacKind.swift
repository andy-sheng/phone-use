import Foundation

/// A Mac's product line, which the iPhone shows as its icon.
public enum RemoteMacKind: String, CaseIterable, Sendable {
    case macBook, iMac, macMini, macStudio, macPro

    /// The line a Mac's model names: its marketing name on Apple silicon ("MacBook Pro (14-inch,
    /// 2023)", "Mac mini (2024)") or its model identifier ("MacBookAir10,1", "Macmini9,1",
    /// "iMacPro1,1"). Identifiers of newer Macs ("Mac15,3") name no line and give nil.
    public init?(model: String) {
        let compact = Self.compact(model)
        let lines: [(String, RemoteMacKind)] = [("macbook", .macBook), ("imac", .iMac), ("macmini", .macMini),
                                                ("macstudio", .macStudio), ("macpro", .macPro)]
        guard let kind = lines.first(where: { compact.hasPrefix($0.0) })?.1 else { return nil }
        self = kind
    }

    /// A guess from a computer name such as "Andy's MacBook Air" or "Andy的Mac mini", which
    /// macOS derives from the model until the user renames the Mac.
    public init?(computerName name: String) {
        let compact = Self.compact(name)
        if compact.contains("macbook") { self = .macBook }
        // "iMac" must start a word, so "Mimi Mac Pro" stays a Mac Pro; "iMac Pro" is an iMac.
        else if name.lowercased().range(of: "(?<![a-z])imac", options: .regularExpression) != nil { self = .iMac }
        else if compact.contains("macmini") { self = .macMini }
        else if compact.contains("macstudio") { self = .macStudio }
        else if compact.contains("macpro") { self = .macPro }
        else { return nil }
    }

    /// The line the Mac's model names, otherwise a guess from its name.
    public init?(model: String?, name: String) {
        guard let kind = model.flatMap(Self.init(model:)) ?? Self(computerName: name) else { return nil }
        self = kind
    }

    /// A model as received from a Mac: trimmed and bounded, nil when empty.
    public static func cleanModel(_ model: String?) -> String? {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { return nil }
        return String(model.prefix(100))
    }

    private static func compact(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace }
    }
}
