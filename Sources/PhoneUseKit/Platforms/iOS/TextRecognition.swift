import CoreGraphics
import Foundation
import Vision

/// Accurate Vision text recognition that keeps working after macOS purges the compiled model.
///
/// Vision compiles its neural text models into small files under
/// `~/Library/Caches/<bundle identifier>/com.apple.e5rt.e5bundlecache`, which macOS may purge.
/// On a nearly full disk `deleted` removes them while the process runs. The loaded runtime keeps
/// their paths, so every accurate request in that process then fails on any compute device with
/// "e5rt_execution_stream_operation_create_precompiled_compute_operation_with_options call
/// failed", 13. Removing the stale folder does not help; only the same bytes or a new process do.
struct TextRecognition: Sendable {
    var languages: [String]
    var minimumTextHeight: Float

    /// Labels with their centres, normalized with the origin at the top left.
    func recognize(_ image: CGImage) throws -> [(String, CGPoint)] {
        // Putting deleted files back before the request also spares a new process the compile.
        let models = VisionModelCache.current
        models?.restore()
        do {
            let labels = try recognizeInProcess(image)
            models?.preserve()
            return labels
        } catch where VisionModelCache.isRuntimeFailure(error) {
            if models?.restore() == true, let labels = try? recognizeInProcess(image) {
                return labels
            }
            // Without a copy of this process's files the runtime stays broken until relaunch.
            // A new process loads, or compiles, the model on its own.
            return try recognizeInNewProcess(image)
        }
    }

    private func recognizeInProcess(_ image: CGImage) throws -> [(String, CGPoint)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.minimumTextHeight = minimumTextHeight
        request.usesLanguageCorrection = false
        request.recognitionLanguages = languages
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { match in
            guard let text = match.topCandidates(1).first?.string else { return nil }
            return (text, CGPoint(x: match.boundingBox.midX, y: 1 - match.boundingBox.midY))
        }
    }

    /// Runs the same request through JavaScript for Automation, which every Mac has. It needs no
    /// Apple Events permission because it only calls Vision.
    private func recognizeInNewProcess(_ image: CGImage) throws -> [(String, CGPoint)] {
        guard let png = ImageEncoding.png(image) else {
            throw DeviceHubError.serviceFailed("Cannot encode the screen for text recognition")
        }
        let manager = FileManager.default
        let file = manager.temporaryDirectory.appendingPathComponent("text-recognition-\(UUID().uuidString).png")
        try png.write(to: file)
        defer { try? manager.removeItem(at: file) }
        let languages = String(decoding: try JSONSerialization.data(withJSONObject: languages), as: UTF8.self)
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", Self.script, file.path, String(minimumTextHeight), languages]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        // Compiling the model takes about 15 s; a cached one loads in a fraction of a second.
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: watchdog)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationStatus == 0,
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[Any]] else {
            let detail = String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw DeviceHubError.serviceFailed("Text recognition failed: "
                + (detail.isEmpty ? "osascript exited with status \(process.terminationStatus)" : detail))
        }
        return rows.compactMap { row in
            guard row.count == 3, let text = row[0] as? String,
                  let x = (row[1] as? NSNumber)?.doubleValue, let y = (row[2] as? NSNumber)?.doubleValue
            else { return nil }
            return (text, CGPoint(x: x, y: y))
        }
    }

    private static let script = """
        ObjC.import('Vision');
        function run(argv) {
          const request = $.VNRecognizeTextRequest.alloc.init;
          request.setRecognitionLevel(0);
          request.setMinimumTextHeight(Number(argv[1]));
          request.setUsesLanguageCorrection(false);
          request.setRecognitionLanguages($(JSON.parse(argv[2])));
          const handler = $.VNImageRequestHandler.alloc.initWithURLOptions(
            $.NSURL.fileURLWithPath(argv[0]), $.NSDictionary.dictionary);
          const error = Ref();
          if (!handler.performRequestsError($.NSArray.arrayWithObject(request), error)) {
            throw new Error(ObjC.unwrap(error[0].description));
          }
          const labels = [];
          const results = request.results;
          for (let i = 0; i < results.count; i++) {
            const match = results.objectAtIndex(i);
            const candidates = match.topCandidates(1);
            if (candidates.count === 0) continue;
            const box = match.boundingBox;
            labels.push([ObjC.unwrap(candidates.objectAtIndex(0).string),
                         box.origin.x + box.size.width / 2, 1 - (box.origin.y + box.size.height / 2)]);
          }
          return JSON.stringify(labels);
        }
        """
}

/// An ordinary copy of this process's compiled models beside Vision's purgeable cache.
struct VisionModelCache: Sendable {
    let cache: URL
    let backup: URL

    /// The runtime names its folder after the bundle identifier, or the process without one.
    static let current: VisionModelCache? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        let owner = caches.appendingPathComponent(
            Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName, isDirectory: true)
        return VisionModelCache(cache: owner.appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true),
                                backup: owner.appendingPathComponent("VisionModelBackup", isDirectory: true))
    }()

    static func isRuntimeFailure(_ error: Error) -> Bool {
        String(describing: error).contains("e5rt")
    }

    /// Copies compiled files that the backup does not hold yet.
    func preserve() {
        copyMissing(from: cache, to: backup)
    }

    /// Writes back compiled files that macOS deleted, and reports whether there were any.
    @discardableResult
    func restore() -> Bool {
        copyMissing(from: backup, to: cache) > 0
    }

    @discardableResult
    private func copyMissing(from source: URL, to destination: URL) -> Int {
        let manager = FileManager.default
        guard let paths = try? manager.subpathsOfDirectory(atPath: source.path) else { return 0 }
        var copied = 0
        for path in paths {
            let file = source.appendingPathComponent(path)
            guard let size = Self.regularFileSize(file) else { continue }
            let target = destination.appendingPathComponent(path)
            if Self.regularFileSize(target) == size { continue }
            // Write new bytes rather than clone, so the copy does not inherit a purgeable mark.
            do {
                let data = try Data(contentsOf: file)
                try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: target, options: .atomic)
                copied += 1
            } catch {
                continue
            }
        }
        return copied
    }

    private static func regularFileSize(_ url: URL) -> Int? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else { return nil }
        return values.fileSize
    }
}
