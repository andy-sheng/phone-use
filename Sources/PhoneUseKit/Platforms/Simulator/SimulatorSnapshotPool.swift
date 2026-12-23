import Compression
import CryptoKit
import Darwin
import Foundation

/// A large file kept in the shared object pool instead of the snapshot's own archive.
struct PooledFile: Codable, Equatable, Sendable {
    /// Relative to the simulator's folder.
    var path: String
    var sha256: String
    var size: Int64
    var mode: UInt16
    /// Modification time, seconds since 1970.
    var modified: Double
    var xattrs: [String: Data]?
}

/// Content-addressed storage shared by every snapshot in a location.
///
/// Simulators hold many large files that change rarely or repeat between them: app bundles,
/// system databases, wallpapers and photos. Each distinct file is kept once, compressed, so a
/// second simulator or a later hibernation of the same one stores only what is new.
struct SnapshotObjectPool: Sendable {
    /// Files at least this large go to the pool; smaller ones stay in the snapshot's archive.
    static let threshold: Int64 = 256 << 10
    static let directoryName = "Objects"

    let root: URL

    init(store: URL) {
        root = store.appendingPathComponent(Self.directoryName, isDirectory: true)
    }

    func objectURL(_ sha256: String) -> URL {
        root.appendingPathComponent(String(sha256.prefix(2)), isDirectory: true)
            .appendingPathComponent(sha256 + ".lzfse")
    }

    func contains(_ sha256: String) -> Bool {
        FileManager.default.fileExists(atPath: objectURL(sha256).path)
    }

    // MARK: Locking

    /// Writers hold the pool shared until their manifest names the objects they added; garbage
    /// collection needs it exclusively, so it never removes an object a hibernation is about to use.
    func lock(exclusive: Bool, wait: Bool) throws -> SnapshotLock? {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try SnapshotLock.acquire(root, exclusive: exclusive, wait: wait)
    }

    // MARK: Adding

    /// Hashes `file`, adds it to the pool if it is new and returns its record and the bytes added.
    func add(_ file: URL, relativePath: String) throws -> (PooledFile, Int64) {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw Self.posixError("stat", file) }
        let digest = try SnapshotEngine.sha256(file)
        let record = PooledFile(path: relativePath, sha256: digest, size: Int64(info.st_size),
                                mode: UInt16(info.st_mode & 0o7777),
                                modified: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9,
                                xattrs: Self.extendedAttributes(file))
        let destination = objectURL(digest)
        guard !FileManager.default.fileExists(atPath: destination.path) else { return (record, 0) }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = root.appendingPathComponent("tmp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Self.compress(file, to: temporary)
        // Another file with the same content may have been added meanwhile, by this hibernation or
        // another; only the one that places the object counts its bytes.
        guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { return (record, 0) }
            throw Self.posixError("rename", destination)
        }
        return (record, SnapshotEngine.fileSize(destination))
    }

    // MARK: Restoring

    /// Writes the file back under `directory`, checking its content against the recorded hash.
    func materialize(_ file: PooledFile, under directory: URL) throws {
        let target = directory.appendingPathComponent(file.path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".phoneuse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let digest = try Self.decompress(objectURL(file.sha256), to: temporary)
        guard digest == file.sha256 else {
            throw DeviceHubError.serviceFailed(L("The shared snapshot object for \(file.path) is damaged; its checksum does not match."))
        }
        for (name, value) in file.xattrs ?? [:] {
            _ = value.withUnsafeBytes { setxattr(temporary.path, name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }
        }
        chmod(temporary.path, mode_t(file.mode))
        let seconds = floor(file.modified)
        var times = [timespec(tv_sec: Int(seconds), tv_nsec: Int((file.modified - seconds) * 1e9)),
                     timespec(tv_sec: Int(seconds), tv_nsec: Int((file.modified - seconds) * 1e9))]
        utimensat(AT_FDCWD, temporary.path, &times, 0)
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        guard rename(temporary.path, target.path) == 0 else { throw Self.posixError("rename", target) }
    }

    // MARK: Garbage collection

    /// Removes objects no snapshot names any more. Skips quietly while a hibernation is adding objects.
    func collectGarbage(referenced: Set<String>) {
        guard let lock = try? lock(exclusive: true, wait: false) else { return }
        defer { lock.release() }
        let fileManager = FileManager.default
        for entry in (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            let name = entry.lastPathComponent
            if name.hasPrefix("tmp-") {
                try? fileManager.removeItem(at: entry)
                continue
            }
            guard name.count == 2 else { continue }
            for object in (try? fileManager.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil)) ?? []
            where object.pathExtension == "lzfse" && !referenced.contains(object.deletingPathExtension().lastPathComponent) {
                try? fileManager.removeItem(at: object)
            }
            rmdir(entry.path)  // Only succeeds once empty.
        }
    }

    /// Bytes the pool occupies.
    func usage() -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        var total: Int64 = 0
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys))
        while let url = walker?.nextObject() as? URL {
            let values = try? url.resourceValues(forKeys: keys)
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
        }
        return total
    }

    // MARK: Streams

    static func compress(_ source: URL, to destination: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else { throw posixError("create", destination) }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var failure: Error?
        let filter = try OutputFilter(.compress, using: .lzfse) { data in
            guard let data, failure == nil else { return }
            do { try output.write(contentsOf: data) } catch { failure = error }
        }
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty {
            try filter.write(chunk)
            if let failure { throw failure }
        }
        try filter.finalize()
        if let failure { throw failure }
        try output.synchronize()
    }

    /// Returns the SHA-256 of the decompressed content.
    static func decompress(_ source: URL, to destination: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else { throw posixError("create", destination) }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        let filter = try InputFilter<Data>(.decompress, using: .lzfse) { length in try input.read(upToCount: length) }
        var hash = SHA256()
        while let page = try filter.readData(ofLength: 4 << 20), !page.isEmpty {
            hash.update(data: page)
            try output.write(contentsOf: page)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func extendedAttributes(_ file: URL) -> [String: Data]? {
        let size = listxattr(file.path, nil, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return nil }
        var names = [CChar](repeating: 0, count: size)
        guard listxattr(file.path, &names, size, XATTR_NOFOLLOW) == size else { return nil }
        var result: [String: Data] = [:]
        for name in names.split(separator: 0).map({ String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }) {
            let length = getxattr(file.path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard length >= 0 else { continue }
            var value = Data(count: length)
            let read = value.withUnsafeMutableBytes { getxattr(file.path, name, $0.baseAddress, length, 0, XATTR_NOFOLLOW) }
            if read == length { result[name] = value }
        }
        return result.isEmpty ? nil : result
    }

    private static func posixError(_ operation: String, _ url: URL) -> Error {
        DeviceHubError.serviceFailed("\(operation) \(url.path): \(String(cString: strerror(errno)))")
    }
}
