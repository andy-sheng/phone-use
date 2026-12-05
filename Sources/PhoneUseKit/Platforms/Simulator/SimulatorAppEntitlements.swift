import Foundation
import Security

/// Reads the entitlements of an app installed in a simulator.
enum SimulatorAppEntitlements {
    static let appGroupsKey = "com.apple.security.application-groups"

    /// App groups the app and its extensions are entitled to.
    static func appGroups(of bundle: URL) -> [String] {
        var groups = Set(entitlements(of: bundle)[appGroupsKey] as? [String] ?? [])
        let plugins = bundle.appendingPathComponent("PlugIns", isDirectory: true)
        for plugin in (try? FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil)) ?? []
        where plugin.pathExtension == "appex" {
            groups.formUnion(entitlements(of: plugin)[appGroupsKey] as? [String] ?? [])
        }
        return groups.sorted()
    }

    /// Xcode links a simulator build's entitlements into its executable and signs it without them;
    /// a bundle signed with its entitlements, such as a device build, carries them in the signature.
    static func entitlements(of bundle: URL) -> [String: Any] {
        if let executable = executable(of: bundle),
           let data = try? Data(contentsOf: executable, options: .alwaysMapped),
           let section = entitlementsSection(in: data),
           let plist = try? PropertyListSerialization.propertyList(from: section, format: nil) as? [String: Any] {
            return plist
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else { return [:] }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess
        else { return [:] }
        return (information as? [String: Any])?[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
    }

    private static func executable(of bundle: URL) -> URL? {
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent("Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let name = info["CFBundleExecutable"] as? String else { return nil }
        return bundle.appendingPathComponent(name)
    }

    /// The `__TEXT,__entitlements` section of a 64-bit Mach-O file or of the first slice of a
    /// universal file that has one.
    static func entitlementsSection(in data: Data, at offset: Int = 0) -> Data? {
        func integer<T: FixedWidthInteger>(_ position: Int, _: T.Type, bigEndian: Bool = false) -> T? {
            guard position >= 0, position + MemoryLayout<T>.size <= data.count else { return nil }
            let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: position, as: T.self) }
            return bigEndian ? T(bigEndian: value) : T(littleEndian: value)
        }
        func name(_ position: Int) -> String {
            guard position >= 0, position + 16 <= data.count else { return "" }
            return String(decoding: data[(data.startIndex + position)..<(data.startIndex + position + 16)].prefix { $0 != 0 }, as: UTF8.self)
        }
        guard let magic = integer(offset, UInt32.self, bigEndian: true) else { return nil }
        switch magic {
        case 0xCAFE_BABE, 0xCAFE_BABF:  // Universal, 32- or 64-bit slice offsets.
            let wide = magic == 0xCAFE_BABF
            guard let count = integer(offset + 4, UInt32.self, bigEndian: true), count < 64 else { return nil }
            for index in 0..<Int(count) {
                let entry = offset + 8 + index * (wide ? 32 : 20)
                let slice = wide ? integer(entry + 8, UInt64.self, bigEndian: true).map(Int.init)
                                 : integer(entry + 8, UInt32.self, bigEndian: true).map(Int.init)
                if let slice, slice > offset, let section = entitlementsSection(in: data, at: slice) { return section }
            }
            return nil
        case 0xCFFA_EDFE:  // MH_MAGIC_64, little-endian.
            guard let commands = integer(offset + 16, UInt32.self) else { return nil }
            var cursor = offset + 32
            for _ in 0..<min(commands, 4096) {
                guard let command = integer(cursor, UInt32.self), let size = integer(cursor + 4, UInt32.self), size > 0 else { return nil }
                if command == 0x19, name(cursor + 8) == "__TEXT", let sections = integer(cursor + 64, UInt32.self) {  // LC_SEGMENT_64
                    for index in 0..<Int(min(sections, 1024)) {
                        let section = cursor + 72 + index * 80
                        guard name(section) == "__entitlements",
                              let length = integer(section + 40, UInt64.self),
                              let start = integer(section + 48, UInt32.self) else { continue }
                        let lower = offset + Int(start), upper = lower + Int(length)
                        guard upper <= data.count else { return nil }
                        return data.subdata(in: (data.startIndex + lower)..<(data.startIndex + upper))
                    }
                }
                cursor += Int(size)
            }
            return nil
        default:
            return nil
        }
    }
}
