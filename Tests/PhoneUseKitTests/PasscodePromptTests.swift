import CoreGraphics
import ImageIO
import XCTest
@testable import PhoneUseKit

/// The prompt timelines follow an iPhone 16 on iOS 26.5: a request starts Face ID, the keypad can
/// flash and hide while it scans, and returns three to five seconds later.
final class PasscodePromptTests: XCTestCase {
    private func pad(dy: CGFloat = 0) -> PasscodeKeypad {
        let keys = Dictionary(uniqueKeysWithValues: "1234567890".enumerated().map { index, digit in
            (digit, CGPoint(x: 0.25 + Double(digit == "0" ? 1 : index % 3) * 0.25, y: 0.38 + Double(index / 3) * 0.11 + dy))
        })
        return PasscodeKeypad(keys: keys, isEmpty: true, progress: PasscodeDotRow(count: 6, filled: 0, bottom: 0.25))
    }

    private final class Device {
        var time = Duration.zero
        var sent = [(request: String, at: Duration)]()
        var unlockAt: Duration?
        var observations = 0
    }

    /// Each capture takes half a second of virtual time, as a keypad frame does on the device.
    private func run(requests: [PasscodePrompt.Request] = [.swipe, .home, .swipe],
                     configure: (Device) -> Void = { _ in },
                     screen: @escaping (Device) throws -> PasscodeScreen) async throws -> (PasscodePrompt.Outcome, Device) {
        let device = Device()
        configure(device)
        let prompt = PasscodePrompt(requests: requests,
            observe: {
                device.time += .milliseconds(500)
                device.observations += 1
                return try screen(device)
            },
            isLocked: { device.unlockAt.map { device.time < $0 } ?? true },
            send: { request in
                device.sent.append((request.rawValue, device.time))
                device.time += .milliseconds(300)
            },
            now: { device.time }, sleep: { device.time += $0 })
        return (try await prompt.present(), device)
    }

    private func since(_ request: String, _ device: Device) -> Duration? {
        device.sent.last { $0.request == request }.map { device.time - $0.at }
    }

    func testWaitsOutTheFaceIDFlashAndReturnsOnlyTheSettledKeypad() async throws {
        let settled = pad(), moving = pad(dy: 0.03)
        let (outcome, device) = try await run { device in
            guard let elapsed = self.since("swipe", device) else { return .other }
            switch elapsed {
            case ..<Duration.milliseconds(500): return .other
            case ..<Duration.milliseconds(1300): return .keypad(settled)  // flash before Face ID scans
            case ..<Duration.milliseconds(3500): return .other            // hidden while Face ID scans
            case ..<Duration.milliseconds(4000): return .appearing
            case ..<Duration.milliseconds(4500): return .keypad(moving)   // still animating in
            default: return .keypad(settled)
            }
        }
        XCTAssertEqual(device.sent.map(\.request), ["swipe"], "Nothing is sent while the prompt runs Face ID")
        XCTAssertEqual(outcome.keypad?.keys, settled.keys)
        let swipe = try XCTUnwrap(device.sent.first).at
        XCTAssertGreaterThanOrEqual(device.time - swipe, .milliseconds(4500) + PasscodePrompt.Timing().stable)
    }

    func testWakesASleepingDisplayBeforeAskingForThePrompt() async throws {
        let (outcome, device) = try await run { device in
            guard let wake = device.sent.first?.at else { return .asleep }
            guard device.sent.count > 1 else { return device.time - wake < .milliseconds(400) ? .asleep : .other }
            return self.since("swipe", device)! > .seconds(2) ? .keypad(self.pad()) : .other
        }
        XCTAssertEqual(outcome.sent, ["wake", "swipe"])
        XCTAssertEqual(device.sent.map(\.request), ["home", "swipe"])
        XCTAssertNotNil(outcome.keypad)
    }

    func testTriesTheNextRequestOnlyAfterThePreviousOneHadTimeToShowThePrompt() async throws {
        let (outcome, device) = try await run(requests: [.home, .swipe]) { device in
            (self.since("swipe", device) ?? .zero) > .seconds(2) ? .keypad(self.pad()) : .other
        }
        XCTAssertEqual(device.sent.map(\.request), ["home", "swipe"])
        XCTAssertGreaterThanOrEqual(device.sent[1].at - device.sent[0].at, PasscodePrompt.Timing().settle)
        XCTAssertNotNil(outcome.keypad)
    }

    func testStopsWithoutFurtherInputWhenFaceIDUnlocks() async throws {
        let (outcome, device) = try await run { device in
            if let swipe = device.sent.first?.at, device.unlockAt == nil { device.unlockAt = swipe + .seconds(2) }
            return .other
        }
        XCTAssertEqual(device.sent.map(\.request), ["swipe"])
        XCTAssertNil(outcome.keypad)
        XCTAssertLessThan(device.time, .seconds(5))
    }

    func testNeverInterruptsAPromptThatStaysOnScreenUnread() async throws {
        let (outcome, device) = try await run { device in device.sent.isEmpty ? .other : .appearing }
        XCTAssertEqual(device.sent.map(\.request), ["swipe"])
        XCTAssertNil(outcome.keypad)
        XCTAssertGreaterThanOrEqual(device.time, PasscodePrompt.Timing().limit)
    }

    func testToleratesALostCaptureButNotAFailingConnection() async throws {
        let (outcome, _) = try await run { device in
            if device.observations == 2 { throw DeviceHubError.connectionClosed }
            return device.sent.isEmpty ? .other : .keypad(self.pad())
        }
        XCTAssertNotNil(outcome.keypad)
        var observations = 0
        do {
            _ = try await run { device in
                observations = device.observations
                throw DeviceHubError.connectionClosed
            }
            XCTFail("Expected the capture error")
        } catch {}
        XCTAssertEqual(observations, 3)
    }

    func testFaceIDIPhonesOpenThePromptWithASwipe() {
        for model in ["iPhone10,3", "iPhone10,6", "iPhone11,8", "iPhone17,3", "iPhone17,5", "iPhone18,1"] {
            XCTAssertEqual(PasscodePrompt.requests(productType: model).first, .swipe, model)
        }
        for model in ["iPhone10,4", "iPhone9,1", "iPhone12,8", "iPhone14,6", "iPad13,4", "iPhone 18 Pro", nil] {
            XCTAssertEqual(PasscodePrompt.requests(productType: model).first, .home, model ?? "nil")
        }
    }

    func testClassifiesRealPromptFramesAndASleepingDisplay() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/DeviceUnlock")
        func read(_ name: String) throws -> PasscodeScreen {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(fixtures.appendingPathComponent(name) as CFURL, nil))
            return try PasscodeScreen.read(XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        }
        guard case .keypad(let pad) = try read("iphone16-faceid.jpg") else { return XCTFail("Expected the keypad") }
        XCTAssertTrue(pad.hasSameLayout(as: pad))
        XCTAssertFalse(pad.hasSameLayout(as: self.pad()))
        // The dots without a readable keypad: the prompt is still drawing it.
        guard case .appearing = try read("iphone16-usb.jpg") else { return XCTFail("Expected the appearing prompt") }

        let context = try XCTUnwrap(CGContext(data: nil, width: 1179, height: 2556, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1179, height: 2556))
        guard case .asleep = try PasscodeScreen.read(XCTUnwrap(context.makeImage())) else { return XCTFail("Expected asleep") }
        // A lock screen on a black wallpaper still shows its clock.
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 150, y: 1950, width: 880, height: 260))
        guard case .other = try PasscodeScreen.read(XCTUnwrap(context.makeImage())) else { return XCTFail("Expected other") }
    }
}
