import CoreVideo
import XCTest
@testable import PhoneUseKit

final class H264FrameEncoderTests: XCTestCase {
    private func pixels(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), 80, CVPixelBufferGetBytesPerRow(pixels) * height)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return pixels
    }

    /// Splits length-prefixed NAL units and returns their types.
    private func nalTypes(_ avcc: Data) -> [UInt8] {
        var types: [UInt8] = [], offset = avcc.startIndex
        while offset + 4 <= avcc.endIndex {
            let length = (0..<4).reduce(0) { ($0 << 8) | Int(avcc[offset + $1]) }
            types.append(avcc[offset + 4] & 31)
            offset += 4 + length
        }
        XCTAssertEqual(offset, avcc.endIndex)
        return types
    }

    func testKeyFramesCarryParameterSetsAndLengthPrefixedUnits() async throws {
        let encoder = H264FrameEncoder()
        let source = VideoFrameSource.pixels(try pixels(width: 320, height: 640))
        let keyResult = try await encoder.encode(source, forceKey: true)
        let key = try XCTUnwrap(keyResult)
        XCTAssertTrue(key.key)
        XCTAssertEqual(key.parameterSets.map { $0.first.map { $0 & 31 } }, [7, 8])
        XCTAssertTrue(nalTypes(key.avcc).contains(5), "an IDR slice")
        XCTAssertEqual(Array(key.annexB.prefix(5)), [0, 0, 0, 1, key.parameterSets[0][0]])

        let deltaResult = try await encoder.encode(source)
        let delta = try XCTUnwrap(deltaResult)
        XCTAssertFalse(delta.key)
        XCTAssertTrue(delta.parameterSets.isEmpty)
        XCTAssertFalse(nalTypes(delta.avcc).isEmpty)
    }

    func testRotationTurnsNativeFramesUpright() async throws {
        let encoder = H264FrameEncoder()
        let source = VideoFrameSource.pixels(try pixels(width: 320, height: 640))
        for (rotation, size) in [(DeviceOrientation.landscapeRight, [640, 320]), (.portraitUpsideDown, [320, 640]),
                                 (.landscapeLeft, [640, 320]), (.portrait, [320, 640])] {
            let result = try await encoder.encode(source, rotation: rotation, forceKey: true)
            let frame = try XCTUnwrap(result)
            XCTAssertEqual([frame.width, frame.height], size, rotation.rawValue)
            XCTAssertTrue(frame.key)
        }
    }

    func testManyDevicesShownAtOnceEachSendSmallerAndFewerFrames() {
        for overUSB in [false, true] {
            var previous = H264FrameEncoder.Configuration.remote(overUSB: overUSB)
            for panes in 2...24 {
                let configuration = H264FrameEncoder.Configuration.remote(overUSB: overUSB, panes: panes)
                XCTAssertLessThanOrEqual(configuration.maximumDimension, previous.maximumDimension, "\(panes) devices")
                XCTAssertLessThanOrEqual(configuration.expectedFrameRate, previous.expectedFrameRate, "\(panes) devices")
                XCTAssertLessThanOrEqual(configuration.maxBitRate, previous.maxBitRate, "\(panes) devices")
                XCTAssertLessThanOrEqual(configuration.minBitRate, configuration.maxBitRate, "\(panes) devices")
                previous = configuration
            }
            XCTAssertEqual(H264FrameEncoder.Configuration.remote(overUSB: overUSB, panes: 4).expectedFrameRate, 60)
            XCTAssertEqual(H264FrameEncoder.Configuration.remote(overUSB: overUSB, panes: 5).expectedFrameRate, 30)
        }
    }

    func testDevicesInSmallWindowsSendSmallerAndFewerFramesThanAnyDrawnLarge() {
        for overUSB in [false, true] {
            let thumbnail = H264FrameEncoder.Configuration.remoteThumbnail(overUSB: overUSB)
            for panes in 1...4 {
                let large = H264FrameEncoder.Configuration.remote(overUSB: overUSB, panes: panes)
                XCTAssertLessThan(thumbnail.maximumDimension, large.maximumDimension, "\(panes) large devices")
                XCTAssertLessThan(thumbnail.expectedFrameRate, large.expectedFrameRate, "\(panes) large devices")
                XCTAssertLessThan(thumbnail.maxBitRate, large.maxBitRate, "\(panes) large devices")
            }
            XCTAssertLessThanOrEqual(thumbnail.minBitRate, thumbnail.maxBitRate)
        }
    }

    func testRemoteConfigurationScalesCapsResolutionAndAdaptsBitRate() async throws {
        let encoder = H264FrameEncoder(configuration: .remote(overUSB: true))
        let source = VideoFrameSource.pixels(try pixels(width: 1290, height: 2796))
        let started = ContinuousClock.now
        let keyEncoded = try await encoder.encode(source, forceKey: true)
        let key = try XCTUnwrap(keyEncoded)
        XCTAssertTrue(key.key)
        XCTAssertLessThanOrEqual(max(key.width, key.height), 2048)

        await encoder.setBitRateScale(0.35)
        var totalBytes = key.avcc.count
        for _ in 0..<29 {
            let deltaEncoded = try await encoder.encode(source)
            let delta = try XCTUnwrap(deltaEncoded)
            XCTAssertFalse(delta.key)
            totalBytes += delta.avcc.count
        }
        let elapsed = ContinuousClock.now - started
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let avgMs = (seconds / 30.0) * 1000.0
        print(String(format: "[Bench] H264FrameEncoder 1290x2796->%dx%d: 30 frames in %.3fs (%.2f ms/frame, %.1f fps, %d B total)",
                     key.width, key.height, seconds, avgMs, 30.0 / max(seconds, 0.0001), totalBytes))
        // GitHub's virtual Macs have measured anything from 12 to 22 ms for the same code, so there the
        // limit only catches an encoder that is far too slow.
        let onCI = ProcessInfo.processInfo.environment["CI"] == "true"
        XCTAssertLessThan(avgMs, onCI ? 1000.0 / 30 : 16.0, "Hardware encoder should keep pace with \(onCI ? 30 : 60) fps")
    }
}
