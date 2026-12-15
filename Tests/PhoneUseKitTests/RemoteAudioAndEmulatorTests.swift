import Foundation
import XCTest
@testable import PhoneUseKit

final class RemoteAudioAndEmulatorTests: XCTestCase {
    @MainActor
    func testListenersShareOneCaptureThatStopsWithTheLastOne() async throws {
        let feeds = RemoteAudioFeeds()
        let counts = Counts()
        let (packets, capture) = AsyncThrowingStream<DeviceAudioPacket, Error>.makeStream()
        let open: @MainActor () async throws -> DeviceAudioStream = {
            counts.opened()
            return DeviceAudioStream(packets: packets) { counts.stopped() }
        }
        let config = DeviceAudioPacket(isConfiguration: true, presentationTime: 0, data: Data([0x11, 0x90]))
        let frame = DeviceAudioPacket(isConfiguration: false, presentationTime: 21_333, data: Data([1, 2]))

        let first = Listener(feeds.listen(to: "a", open: open))
        capture.yield(config)
        try await waitUntil { first.packets == [config] }
        // A later listener joins the capture and hears the format first.
        let second = Listener(feeds.listen(to: "a", open: open))
        try await waitUntil { second.packets == [config] }
        capture.yield(frame)
        try await waitUntil { first.packets == [config, frame] && second.packets == [config, frame] }
        XCTAssertEqual(counts.opens, 1)
        XCTAssertEqual(feeds.listeningDevices, ["a"])

        first.task.cancel()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(counts.stops, 0, "another listener still hears it")
        second.task.cancel()
        try await waitUntil { counts.stops == 1 }
        XCTAssertEqual(feeds.listeningDevices, [])
    }

    @MainActor
    func testAFailedCaptureEndsEveryListenerWithItsError() async throws {
        let feeds = RemoteAudioFeeds()
        let listener = Listener(feeds.listen(to: "a") {
            throw DeviceHubError.daemon(code: "androidAudioUnsupported", message: "old")
        })
        try await waitUntil { listener.failure != nil }
        guard case DeviceHubError.daemon(code: "androidAudioUnsupported", _)? = listener.failure else {
            return XCTFail("expected the daemon's error, got \(String(describing: listener.failure))")
        }
        XCTAssertEqual(feeds.listeningDevices, [])
    }

    func testTheRelayReadsAACPacketsAfterTheToken() async throws {
        var data = AndroidAudioRelay.aacCodec
        data.append(Self.header(config: true, time: 0, size: 2)); data.append(contentsOf: [0x11, 0x90])
        data.append(Self.header(config: false, time: 21_333, size: 3)); data.append(contentsOf: [7, 8, 9])
        let transport = ScriptedTransport(data)
        let released = Counts()
        let stream = AndroidAudioRelay.stream(endpoint: AndroidVideoEndpoint(port: 9, token: "token-token-token"),
                                              transportFactory: { _ in transport }) { released.stopped() }
        var iterator = stream.packets.makeAsyncIterator()
        let config = try await iterator.next()
        let frame = try await iterator.next()
        XCTAssertEqual(config, DeviceAudioPacket(isConfiguration: true, presentationTime: 0, data: Data([0x11, 0x90])))
        XCTAssertEqual(frame, DeviceAudioPacket(isConfiguration: false, presentationTime: 21_333, data: Data([7, 8, 9])))
        XCTAssertEqual(transport.writes, [Data("token-token-token\n".utf8)])
        stream.stop()
        try await waitUntil { released.stops == 1 && transport.isClosed }
    }

    func testTheRelayRejectsACodecOtherThanAAC() async throws {
        let stream = AndroidAudioRelay.stream(endpoint: AndroidVideoEndpoint(port: 9, token: "t"),
                                              transportFactory: { _ in ScriptedTransport(Data("opus".utf8)) }) {}
        var iterator = stream.packets.makeAsyncIterator()
        do {
            _ = try await iterator.next()
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue(String(describing: error).contains("AAC"))
        }
    }

    func testAudioTimestampsFollowTheDeviceAndReanchorWhenTheClocksDrift() {
        var clock = AudioClock()
        XCTAssertEqual(clock.timestamp(5_000, now: 1_000_000), 1_000_000)
        XCTAssertEqual(clock.timestamp(26_333, now: 1_030_000), 1_021_333, "steady device timing, not arrival jitter")
        XCTAssertEqual(clock.timestamp(47_666, now: 1_900_000), 1_900_000, "a gap far from the device timing re-anchors")
        XCTAssertEqual(clock.timestamp(10, now: 2_000_000), 2_000_000, "a restarted device clock re-anchors")
    }

    func testEmulatorsAreFoundInTheSDKAndNamedSafely() {
        let executable: Set<String> = ["/sdk/emulator/emulator", "/Users/me/Library/Android/sdk/emulator/emulator"]
        XCTAssertEqual(AndroidEmulators.emulatorPath(adb: nil, environment: ["ANDROID_HOME": "/sdk"], home: "/Users/me",
                                                     isExecutable: executable.contains), "/sdk/emulator/emulator")
        XCTAssertEqual(AndroidEmulators.emulatorPath(adb: "/sdk/platform-tools/adb", environment: [:], home: "/nowhere",
                                                     isExecutable: executable.contains), "/sdk/emulator/emulator")
        XCTAssertEqual(AndroidEmulators.emulatorPath(adb: "/opt/homebrew/bin/adb", environment: [:], home: "/Users/me",
                                                     isExecutable: executable.contains),
                       "/Users/me/Library/Android/sdk/emulator/emulator")
        XCTAssertNil(AndroidEmulators.emulatorPath(adb: nil, environment: [:], home: "/nowhere", isExecutable: executable.contains))

        for name in ["Pixel_8_API_35", "Medium-Phone.2"] { XCTAssertTrue(AndroidEmulators.isValidName(name), name) }
        for name in ["", "-wipe-data", "INFO    | Storing crashdata", "a/b", "名字", String(repeating: "a", count: 129)] {
            XCTAssertFalse(AndroidEmulators.isValidName(name), name)
        }
        let avd = DeviceSummary(avd: "Pixel_8_API_35")
        XCTAssertEqual(avd.id, "avd:Pixel_8_API_35")
        XCTAssertEqual(avd.stoppedAVDName, "Pixel_8_API_35")
        XCTAssertTrue(avd.isAndroid)
        XCTAssertFalse(avd.isReady)
    }

    private static func header(config: Bool, time: UInt64, size: UInt32) -> Data {
        var data = Data()
        let flags = (config ? UInt64(1) << 63 : 0) | time
        for shift in stride(from: 56, through: 0, by: -8) { data.append(UInt8((flags >> UInt64(shift)) & 0xFF)) }
        for shift in stride(from: 24, through: 0, by: -8) { data.append(UInt8((size >> UInt32(shift)) & 0xFF)) }
        return data
    }

    private func waitUntil(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out")
    }
}

private final class Counts: @unchecked Sendable {
    private let lock = NSLock()
    private var openCount = 0
    private var stopCount = 0
    var opens: Int { lock.withLock { openCount } }
    var stops: Int { lock.withLock { stopCount } }
    func opened() { lock.withLock { openCount += 1 } }
    func stopped() { lock.withLock { stopCount += 1 } }
}

/// Collects what a listener hears until cancelled.
@MainActor
private final class Listener {
    var packets: [DeviceAudioPacket] = []
    var failure: Error?
    var task: Task<Void, Never>!

    init(_ stream: AsyncThrowingStream<DeviceAudioPacket, Error>) {
        task = Task { [weak self] in
            do {
                for try await packet in stream { self?.packets.append(packet) }
            } catch {
                self?.failure = error
            }
        }
    }
}

private final class ScriptedTransport: ScrcpyVideoTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: Data
    private var closed = false
    private var output: [Data] = []
    private var pending: CheckedContinuation<Data, Error>?
    init(_ data: Data) { buffer = data }
    var writes: [Data] { lock.withLock { output } }
    var isClosed: Bool { lock.withLock { closed } }
    func open() async throws {}
    func write(_ data: Data) async throws { lock.withLock { output.append(data) } }
    func read(exactly count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if closed {
                lock.unlock()
                continuation.resume(throwing: DeviceHubError.connectionClosed)
            } else if buffer.count >= count {
                let data = Data(buffer.prefix(count))
                buffer.removeFirst(count)
                lock.unlock()
                continuation.resume(returning: data)
            } else {
                pending = continuation
                lock.unlock()
            }
        }
    }
    func close() {
        lock.lock()
        closed = true
        let waiting = pending
        pending = nil
        lock.unlock()
        waiting?.resume(throwing: DeviceHubError.connectionClosed)
    }
}
