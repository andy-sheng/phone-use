import AVFoundation
import XCTest
@testable import PhoneUseKit

final class ScreenRecordingTests: XCTestCase {
    func testCancelledStopWaitsForPlatformToolToFinishWriting() async throws {
        let url = try destination()
        let ready = url.deletingLastPathComponent().appendingPathComponent("ready")
        let process = Process()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Ignore the interrupt so stdin can deterministically control when the
        // fake recording tool finishes saving its file.
        process.arguments = ["-c", "trap '' INT; touch \"$2\"; read line; printf complete > \"$1\"",
                             "recording-test", url.path, ready.path]
        process.standardInput = input
        let recording = try ScreenRecording(process: process, destination: url)
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: ready.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
        let entered = expectation(description: "Stopping recording")
        let prematureStop = expectation(description: "Must finish saving before returning")
        prematureStop.isInverted = true
        let stop = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            entered.fulfill()
            defer { if process.isRunning { prematureStop.fulfill() } }
            return try await recording.stop()
        }
        await fulfillment(of: [entered], timeout: 2)
        await fulfillment(of: [prematureStop], timeout: 0.1)
        try input.fileHandleForWriting.close()
        let saved = try await stop.value
        XCTAssertEqual(saved, url)
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "complete")
        XCTAssertFalse(recording.isRunning)
    }

    private func destination() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("recording.mp4")
    }

    private func frame(width: Int = 64, height: Int = 96) throws -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         nil, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 128, CVPixelBufferGetBytesPerRow(buffer) * height)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: buffer, formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: buffer, formatDescription: try XCTUnwrap(format), sampleTiming: &timing,
            sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }

    func testUSBFramesProducePlayableMoviesAndSinkCanRecordAgain() async throws {
        let sink = ScreenRecordingSink()
        let url = try destination()
        let recording = try sink.start(to: url)
        // Another client, such as an agent beside the preview, records the same frames.
        let concurrent = try sink.start(to: destination())
        for _ in 0..<5 {
            sink.append(try frame())
            try await Task.sleep(for: .milliseconds(40))
        }
        let saved = try await recording.stop()
        XCTAssertEqual(saved, url)
        XCTAssertFalse(recording.isRunning)
        XCTAssertTrue(concurrent.isRunning)
        let other = try await concurrent.stop()
        let otherDuration = try await AVURLAsset(url: other).load(.duration).seconds
        XCTAssertGreaterThan(otherDuration, 0.1)
        sink.append(try frame()) // A late capture callback cannot append to the finished writer.
        let asset = AVURLAsset(url: saved)
        let duration = try await asset.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0.1)
        let image = try await AVAssetImageGenerator(asset: asset).image(at: .zero).image
        XCTAssertEqual(image.width, 64)
        XCTAssertEqual(image.height, 96)
        let second = try sink.start(to: destination())
        sink.append(try frame())
        _ = try await second.stop()
    }

    func testStoppingWithoutFramesFailsAndRemovesEmptyFile() async throws {
        let url = try destination()
        let recording = try StreamRecording(destination: url)
        do { _ = try await recording.stop(); XCTFail("Empty recording must not report success") }
        catch { XCTAssertTrue(String(describing: error).contains("No video frames")) }
        XCTAssertFalse(recording.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testCompressedVideoWaitsForKeyframeAndRemuxesPlayableMovie() async throws {
        let source = try StreamRecording(destination: destination())
        for _ in 0..<6 {
            source.append(try frame())
            try await Task.sleep(for: .milliseconds(40))
        }
        let sourceURL = try await source.stop()
        let asset = AVURLAsset(url: sourceURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var samples: [CMSampleBuffer] = []
        while let sample = output.copyNextSampleBuffer() { samples.append(sample) }
        XCTAssertEqual(reader.status, .completed)
        let delta = try XCTUnwrap(samples.first {
            let attachments = CMSampleBufferGetSampleAttachmentsArray($0, createIfNecessary: false) as? [[CFString: Any]]
            return attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool == true
        })
        let incomplete = try StreamRecording(destination: destination())
        incomplete.append(delta)
        do { _ = try await incomplete.stop(); XCTFail("Delta frames cannot start a movie") }
        catch { XCTAssertTrue(String(describing: error).contains("No video frames")) }

        let recording = try StreamRecording(destination: destination())
        recording.append(delta) // Joining mid-stream must wait for the next keyframe.
        for sample in samples {
            recording.append(sample)
            try await Task.sleep(for: .milliseconds(40))
        }
        let saved = try await recording.stop()
        let image = try await AVAssetImageGenerator(asset: AVURLAsset(url: saved)).image(at: .zero).image
        XCTAssertEqual(image.width, 64)
        XCTAssertEqual(image.height, 96)
    }

    /// A recording that starts between keyframes opens on the frame shown at that moment: the
    /// frames since the last keyframe decode it and are edited out of the movie.
    func testCompressedRecordingStartsMidStreamWithoutWaitingForAKeyframe() async throws {
        let samples = try await compressedSamples(count: 8)
        XCTAssertTrue(StreamRecording.isSync(samples[0]))
        XCTAssertFalse(samples.dropFirst().contains(where: StreamRecording.isSync), "one keyframe, then deltas")
        let sink = ScreenRecordingSink()
        for sample in samples.prefix(5) {
            sink.append(sample)
            try await Task.sleep(for: .milliseconds(40))
        }
        let beforeStart = ProcessInfo.processInfo.systemUptime
        let recording = try sink.start(to: destination())
        let afterStart = ProcessInfo.processInfo.systemUptime
        for sample in samples.dropFirst(5) {
            sink.append(sample)
            try await Task.sleep(for: .milliseconds(40))
        }
        let beforeStop = ProcessInfo.processInfo.systemUptime
        let saved = try await recording.stop()
        let afterStop = ProcessInfo.processInfo.systemUptime
        let asset = AVURLAsset(url: saved)
        let duration = try await asset.load(.duration).seconds
        // The movie runs from start to stop, however long writing the preroll and the file takes.
        XCTAssertGreaterThanOrEqual(duration, beforeStop - afterStart - 0.01)
        XCTAssertLessThanOrEqual(duration, afterStop - beforeStart + 0.05, "the movie starts when recording started, not at the keyframe")
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let segments = try await track.load(.segments)
        let segment = try XCTUnwrap(segments.first)
        XCTAssertGreaterThan(segment.timeMapping.source.start.seconds, 0.1, "preroll frames are edited out")
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: .zero).image
        XCTAssertEqual(image.width, 64)
        XCTAssertEqual(image.height, 96)

        // A still screen sends no new frames; the frame on screen still makes a movie.
        // It lasts as long as the recording, and does not replay the frames that led up to it.
        let beforeStill = ProcessInfo.processInfo.systemUptime
        let still = try sink.start(to: destination())
        let afterStill = ProcessInfo.processInfo.systemUptime
        try await Task.sleep(for: .milliseconds(100))
        let beforeStillStop = ProcessInfo.processInfo.systemUptime
        let stillAsset = AVURLAsset(url: try await still.stop())
        let afterStillStop = ProcessInfo.processInfo.systemUptime
        let stillDuration = try await stillAsset.load(.duration).seconds
        XCTAssertGreaterThanOrEqual(stillDuration, beforeStillStop - afterStill - 0.01)
        XCTAssertLessThanOrEqual(stillDuration, afterStillStop - beforeStill + 0.05)
        let stillTracks = try await stillAsset.loadTracks(withMediaType: .video)
        let stillSegments = try await XCTUnwrap(stillTracks.first).load(.segments)
        XCTAssertGreaterThan(try XCTUnwrap(stillSegments.first).timeMapping.source.start.seconds, 0.1)
        let stillImage = try await AVAssetImageGenerator(asset: stillAsset).image(at: .zero).image
        XCTAssertEqual(stillImage.width, 64)

        sink.reset()
        let empty = try sink.start(to: destination())
        do { _ = try await empty.stop(); XCTFail("After a reset, nothing leads up to the next keyframe") }
        catch { XCTAssertTrue(String(describing: error).contains("No video frames")) }
    }

    func testPrerollKeepsOnlyCompressedFramesFromTheLastKeyframe() async throws {
        let samples = try await compressedSamples(count: 4)
        var preroll = RecordingPreroll()
        preroll.append(samples[1], at: 0)
        XCTAssertTrue(preroll.samples.isEmpty, "a delta without its keyframe cannot start a movie")
        for (index, sample) in samples.enumerated() { preroll.append(sample, at: Double(index)) }
        XCTAssertEqual(preroll.samples.map(\.uptime), [0, 1, 2, 3])
        preroll.append(samples[0], at: 4)
        XCTAssertEqual(preroll.samples.map(\.uptime), [4], "a keyframe starts over")
        preroll.append(try frame(), at: 5)
        XCTAssertTrue(preroll.samples.isEmpty, "pixel buffers are never held")
    }

    /// H.264 samples as a remuxing stream delivers them: one keyframe, then deltas.
    private func compressedSamples(count: Int) async throws -> [CMSampleBuffer] {
        let source = try StreamRecording(destination: destination())
        for _ in 0..<count {
            source.append(try frame())
            try await Task.sleep(for: .milliseconds(20))
        }
        let asset = AVURLAsset(url: try await source.stop())
        let reader = try AVAssetReader(asset: asset)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var samples: [CMSampleBuffer] = []
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) > 0 { samples.append(sample) }
        }
        XCTAssertEqual(reader.status, .completed)
        return samples
    }

    func testRotationStopsRecordingAndKeepsPlayablePrefix() async throws {
        let recording = try StreamRecording(destination: destination())
        recording.append(try frame())
        try await Task.sleep(for: .milliseconds(50))
        recording.append(try frame(width: 96, height: 64))
        XCTAssertFalse(recording.isRunning)
        do { _ = try await recording.stop(); XCTFail("Rotation should report why recording ended") }
        catch { XCTAssertTrue(String(describing: error).contains("format changed")) }
        _ = try await AVAssetImageGenerator(asset: AVURLAsset(url: recording.destination)).image(at: .zero)
    }

    func testStreamFailureFinishesInsteadOfLeavingRecordingActive() async throws {
        let sink = ScreenRecordingSink()
        let recording = try sink.start(to: destination())
        sink.append(try frame())
        sink.fail("Disconnected")
        XCTAssertFalse(recording.isRunning)
        do { _ = try await recording.stop(); XCTFail("Stream failure should be reported") }
        catch { XCTAssertEqual(String(describing: error), "Disconnected") }
    }

    func testDeviceSettingsSupportDoesNotClaimPhysicalScreenRecording() throws {
        let settings = DeviceSettings(backend: DeviceCtlSettings(identifier: "physical-device"))
        XCTAssertFalse(settings.canRecord)
        XCTAssertThrowsError(try settings.startRecording(to: destination()))
        let simulator = DeviceSettings(backend: DeviceCtlSettings(identifier: "simulator"),
            recordingBackend: SimctlSettings(identifier: "simulator"))
        XCTAssertEqual(simulator.canRecord, SimulatorTools.developerDirectory() != nil)
        XCTAssertTrue(simulator.recordingBackend is SimctlSettings)
    }

    func testNativeRecordingRequiresTheReportedCapability() {
        XCTAssertFalse(DeviceCtlSettings.supportsRecording([:]))
        XCTAssertFalse(DeviceCtlSettings.supportsRecording(["capabilities": [
            ["featureIdentifier": "com.apple.coredevice.feature.customizeappearancesettings"],
        ]]))
        let supported = DeviceCtlSettings.supportsRecording(["capabilities": [
            ["featureIdentifier": "com.apple.coredevice.feature.screenrecording", "name": "Screen Recording"],
        ]])
        XCTAssertTrue(supported)
        let settings = DeviceSettings(backend: DeviceCtlSettings(identifier: "supported-device", canRecord: supported))
        XCTAssertTrue(settings.canRecord)
    }

    func testLockUsesShortPowerPressInsteadOfSiriHold() throws {
        let usage = try XCTUnwrap(HardwareButton.lock.usage)
        let down = HIDReports.buttonMessage(page: usage.page, code: usage.code, down: true)
        XCTAssertEqual(down["payload"]?["usagePage"], .uint64(0x0C))
        XCTAssertEqual(down["payload"]?["usageCode"], .uint64(0x30))
        XCTAssertEqual(down["payload"]?["state"], .uint64(1))
        XCTAssertEqual(HardwareButton.lock.usage?.code, 0x30)
        XCTAssertEqual(HardwareButton.lock.defaultHold, .milliseconds(100))
        XCTAssertEqual(HardwareButton.siri.defaultHold, .seconds(1))
        XCTAssertEqual(SimulatorInput.button(.lock), .source(1))
    }

    func testScreenshotHoldsSideButtonAndVolumeUpTogether() async throws {
        let buttons = try HardwareButton.iOSButtons([.screenshot], duration: nil, hasHomeButton: false)
        XCTAssertEqual(buttons, [.lock, .volumeUp])
        XCTAssertEqual(try HardwareButton.iOSButtons([.lock], duration: nil, hasHomeButton: true), [.lock])
        for refused: [HardwareButton] in [[.screenshot], [.lock, .home], [.home, .lock]] {
            XCTAssertThrowsError(try HardwareButton.iOSButtons(refused, duration: nil, hasHomeButton: true))
        }
        // A longer hold brings up the power off and Emergency SOS sliders.
        XCTAssertEqual(HardwareButton.defaultHold(buttons), .milliseconds(100))
        XCTAssertEqual(SimulatorInput.defaultHold(buttons), .milliseconds(100))

        var events: [String] = []
        try await HardwareButton.hold(buttons, for: .milliseconds(1)) { events.append("\($0.rawValue) \($1 ? "down" : "up")") }
        XCTAssertEqual(events, ["lock down", "volume_up down", "volume_up up", "lock up"])
    }

    func testCombinationsAreCheckedBeforeAnyButtonIsPressed() throws {
        XCTAssertNoThrow(try HardwareButton.check([.lock, .volumeUp, .volumeDown], duration: .seconds(1)))
        XCTAssertThrowsError(try HardwareButton.check([], duration: nil))
        XCTAssertThrowsError(try HardwareButton.check([.lock, .lock], duration: nil))
        XCTAssertThrowsError(try HardwareButton.check([.screenshot, .home], duration: nil))
        XCTAssertThrowsError(try HardwareButton.check([.screenshot], duration: .seconds(1)))

        // iPhone places an emergency call when the side button and a volume button stay down.
        for volume in [HardwareButton.volumeUp, .volumeDown] {
            XCTAssertNoThrow(try HardwareButton.iOSButtons([volume, .lock], duration: .seconds(3), hasHomeButton: false))
            XCTAssertThrowsError(try HardwareButton.iOSButtons([volume, .lock], duration: .seconds(3.1), hasHomeButton: false))
        }
        XCTAssertNoThrow(try HardwareButton.iOSButtons([.volumeUp, .volumeDown], duration: .seconds(10), hasHomeButton: false))
        XCTAssertNoThrow(try HardwareButton.iOSButtons([.lock], duration: .seconds(10), hasHomeButton: false))
    }

    func testFailedPressReleasesEveryButtonThatMayBeDown() async {
        struct Broken: Error {}
        var events: [String] = []
        do {
            try await HardwareButton.hold([.lock, .volumeUp], for: .milliseconds(1)) { button, down in
                events.append("\(button.rawValue) \(down ? "down" : "up")")
                if button == .volumeUp, down { throw Broken() }
            }
            XCTFail("The failure was swallowed")
        } catch { XCTAssertTrue(error is Broken) }
        XCTAssertEqual(events, ["lock down", "volume_up down", "volume_up up", "lock up"])
    }

    func testEdgeTouchesNameTheirStartingEdge() {
        // Checked on an iOS 26.5 iPhone: bottom goes Home, top opens Notification Center and
        // left navigates back; raw touchscreen reports starting on those edges do nothing.
        XCTAssertEqual(DigitizerEdge(x: 0.5, y: 1), .bottom)
        XCTAssertEqual(DigitizerEdge(x: 0.5, y: 0.99), .bottom)
        XCTAssertEqual(DigitizerEdge(x: 0.5, y: 0), .top)
        XCTAssertEqual(DigitizerEdge(x: 0, y: 0.5), .left)
        XCTAssertEqual(DigitizerEdge(x: 1, y: 0.5), .right)
        XCTAssertEqual(DigitizerEdge(x: 0, y: 1), .bottom)
        XCTAssertEqual(DigitizerEdge(x: 0.5, y: 0.95), .none)
        XCTAssertEqual(DigitizerEdge.bottom.rawValue, 3)
        XCTAssertEqual(DigitizerEdge.left.rawValue, 2)

        let move = HIDReports.digitizerMessage(.moved, x: 0.5, y: 1.2, edge: .bottom)
        XCTAssertEqual(move["messageType"], "IndigoDigitizerEvent")
        XCTAssertEqual(move["featureIdentifier"], "com.apple.coredevice.feature.remote.hid.digitizer")
        XCTAssertEqual(move["payload"]?["eventType"], .uint64(1))
        XCTAssertEqual(move["payload"]?["edge"], .uint64(3))
        XCTAssertEqual(move["payload"]?["pointOne"]?["y"], .double(1))
        XCTAssertEqual(HIDReports.digitizerMessage(.began, x: 0, y: 0, edge: .top)["payload"]?["eventType"], .uint64(0))
        XCTAssertEqual(HIDReports.digitizerMessage(.ended, x: 0, y: 0, edge: .top)["payload"]?["eventType"], .uint64(2))
    }
}
