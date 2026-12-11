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
}
