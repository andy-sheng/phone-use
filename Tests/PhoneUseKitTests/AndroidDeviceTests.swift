import CoreGraphics
import Foundation
import XCTest
@testable import PhoneUseKit

final class AndroidDeviceTests: XCTestCase {
    func testOlderDaemonDefaultsToIOS() throws {
        let device = try decodeDevice()
        XCTAssertEqual(device.platform, .ios)
        XCTAssertEqual(device.platformName, "iPhone")
        XCTAssertEqual(device.deviceIcon, "iphone")
        XCTAssertEqual(device.deviceIdentifier, "example-udid")
        XCTAssertEqual(device.osDescription, "iOS 27.0")
        XCTAssertEqual(device.modelName, "iPhone 17 Pro")
        let opened = try JSONDecoder().decode(DaemonClient.OpenedDevice.self,
            from: Data(#"{"udid":"example-udid","services":[]}"#.utf8))
        XCTAssertNil(opened.display)
    }

    func testAndroidSummaryPreservesPlatformAndAuthorizationStates() throws {
        for state in ["unauthorized", "offline", "ready"] {
            let device = try decodeDevice(["platform": "android", "udid": "android:emulator-5554",
                "productType": "Pixel 9", "productVersion": "16", "state": state])
            XCTAssertTrue(device.isAndroid)
            XCTAssertTrue(device.isAttached)
            XCTAssertEqual(device.isReady, state == "ready")
            XCTAssertEqual(device.deviceIdentifier, "emulator-5554")
            XCTAssertEqual(device.platformName, "Android")
            XCTAssertEqual(device.deviceIcon, "candybarphone")
            XCTAssertEqual(device.osDescription, "Android 16")
            XCTAssertEqual(device.modelName, "Pixel 9")
            XCTAssertEqual(try JSONDecoder().decode(DeviceSummary.self, from: JSONEncoder().encode(device)), device)
        }
        let ipad = try decodeDevice(["productType": "iPad14,5"])
        XCTAssertEqual(ipad.platformName, "iPad")
        XCTAssertEqual(ipad.deviceIcon, "ipad")
    }

    func testScreenCutoutsKeepOnlyRectanglesOnTheScreen() throws {
        let display = try JSONDecoder().decode(DisplayInfo.self, from: Data("""
            {"pixelWidth": 1188, "pixelHeight": 2790, "pointScale": 1, "androidRotation": 2,
             "screenCutouts": [[0.44529, 0, 0.10943, 0.03047], [0.5, 0.5, 0, 0.1], [0.1, -0.1, 0.1, 0.1], [0.4]]}
            """.utf8))
        XCTAssertEqual(display.uprightScreenCutouts, [CGRect(x: 0.44529, y: 0, width: 0.10943, height: 0.03047)])
        // Older daemons send no cutouts.
        let older = try JSONDecoder().decode(DisplayInfo.self, from: Data("""
            {"pixelWidth": 1080, "pixelHeight": 2400, "pointScale": 1}
            """.utf8))
        XCTAssertEqual(older.uprightScreenCutouts, [])
    }

    func testPreviewsCountDensityIndependentPixelsButInputKeepsPixels() throws {
        func display(_ json: String) throws -> DisplayInfo {
            try JSONDecoder().decode(DisplayInfo.self, from: Data(json.utf8))
        }
        let phone = try display("""
            {"pixelWidth": 1188, "pixelHeight": 2790, "pointScale": 1, "androidRotation": 0, "androidDensity": 520}
            """)
        XCTAssertEqual(phone.previewPointWidth, 1188.0 * 160 / 520, accuracy: 0.001)
        XCTAssertEqual(phone.pointWidth, 1188, "Android input and MCP coordinates are display pixels")
        let turned = try display("""
            {"pixelWidth": 2790, "pixelHeight": 1188, "pointScale": 1, "androidRotation": 1, "androidDensity": 520}
            """)
        XCTAssertEqual(turned.previewPointWidth / phone.previewPointWidth, 2790.0 / 1188, accuracy: 0.001)

        // Without a density the phone still shows at a phone's size, whichever way it is turned.
        let unknown = try display(#"{"pixelWidth": 1080, "pixelHeight": 2400, "pointScale": 1, "androidRotation": 0}"#)
        XCTAssertEqual(unknown.previewPointWidth, 412, accuracy: 0.001)
        let unknownTurned = try display(#"{"pixelWidth": 2400, "pixelHeight": 1080, "pointScale": 1, "androidRotation": 1}"#)
        XCTAssertEqual(unknownTurned.previewPointWidth, 412 * 2400.0 / 1080, accuracy: 0.001)

        XCTAssertEqual(DisplayInfo(pixelWidth: 1206, pixelHeight: 2622, pointScale: 3).previewPointWidth, 402)
    }

    func testAndroidOnlyButtonsHaveNoIOSHIDUsage() {
        XCTAssertNil(HardwareButton.back.usage)
        XCTAssertNil(HardwareButton.appSwitch.usage)
        XCTAssertNotNil(HardwareButton.home.usage)
    }

    func testQueuedMovesPreserveTouchBoundaries() {
        let queue = TouchEventQueue(coalesceMoves: true)
        for (phase, x) in [(TouchPhase.began, 0), (.moved, 0.2), (.moved, 0.4), (.ended, 0.4),
                            (.began, 0.5), (.moved, 0.6), (.ended, 0.6)] {
            queue.enqueue(phase, x: x, y: x)
        }
        var events: [QueuedTouch] = []
        while case .touch(let event) = queue.next() { events.append(event) }
        XCTAssertEqual(events.map(\.phase), [.began, .moved, .ended, .began, .moved, .ended])
        XCTAssertEqual(events[1].x, 0.4)
        queue.finish()
        queue.enqueue(.began, x: 0, y: 0)
        XCTAssertNil(queue.next())
    }

    func testQueuedKeystrokesRespectTouchOrderAndCanBeDiscardedOnBlur() {
        let queue = TouchEventQueue(coalesceMoves: true)
        queue.enqueue(.ended, x: 0, y: 0)
        queue.enqueue(.init(.tab))
        queue.enqueue(.init(.left, shift: true))
        queue.enqueue(.began, x: 1, y: 1)
        queue.enqueue(.init(.enter))
        guard case .touch(let first) = queue.next(), case .keyboard(let keys) = queue.next() else {
            return XCTFail("The focus click must reach the device before the first keystroke")
        }
        XCTAssertEqual(first.phase, .ended)
        XCTAssertEqual(keys, [.init(.tab), .init(.left, shift: true)])
        queue.discardKeystrokes()
        guard case .touch(let touch) = queue.next() else { return XCTFail("Missing subsequent click") }
        XCTAssertEqual(touch.phase, .began)
        XCTAssertNil(queue.next())
    }

    func testIOSQueueDoesNotCoalesceMoves() {
        let queue = TouchEventQueue(coalesceMoves: false)
        queue.enqueue(.moved, x: 0.2, y: 0.2)
        queue.enqueue(.moved, x: 0.4, y: 0.4)
        guard case .touch(let first) = queue.next(), case .touch(let second) = queue.next() else {
            return XCTFail("Missing touch events")
        }
        XCTAssertEqual(first.x, 0.2)
        XCTAssertEqual(second.x, 0.4)
    }

    func testTouchErrorCallbackCanBeReboundDuringDelivery() {
        let handlers = TouchErrorHandlerBox()
        let first = expectation(description: "original preview receives failure")
        let second = expectation(description: "replacement preview receives failure")
        handlers.handler = { message in
            XCTAssertEqual(message, "inputNotAllowed")
            handlers.handler = { next in
                XCTAssertEqual(next, "disconnected")
                second.fulfill()
            }
            first.fulfill()
        }
        DispatchQueue.global().async {
            handlers.report("inputNotAllowed")
            handlers.report("disconnected")
        }
        wait(for: [first, second], timeout: 2)
        handlers.handler = nil
        XCTAssertNil(handlers.handler)
    }

    func testFailedAndroidGesturePreservesPermissionErrorAndNextGestureCanRetry() async {
        let queue = TouchEventQueue(coalesceMoves: true)
        for phase in [TouchPhase.began, .moved, .moved, .ended, .began, .moved, .ended] {
            queue.enqueue(phase, x: 0.5, y: 0.5)
        }
        let sender = FailingGestureSender()
        let errors = CollectedTouchErrors()
        var delivery = QueuedTouchDelivery(suppressFailedGestures: true) { event in
            try await sender.send(event)
        } reportError: { message in
            errors.append(message)
        }
        while case .touch(let event) = queue.next() { await delivery.deliver(event) }
        let sent = await sender.phases
        XCTAssertEqual(sent, [.began, .ended, .began, .moved, .ended])
        XCTAssertEqual(errors.values, ["Enable USB debugging security settings"])
    }

    func testIOSTouchDeliveryStillReportsEachFailureAndSendsMoves() async {
        let sender = FailingGestureSender()
        let errors = CollectedTouchErrors()
        var delivery = QueuedTouchDelivery(suppressFailedGestures: false) { event in
            try await sender.send(event)
        } reportError: { message in
            errors.append(message)
        }
        for phase in [TouchPhase.began, .moved, .ended] {
            await delivery.deliver(QueuedTouch(phase: phase, x: 0.5, y: 0.5))
        }
        let sent = await sender.phases
        XCTAssertEqual(sent, [.began, .moved, .ended])
        XCTAssertEqual(errors.values, ["Enable USB debugging security settings", "No touch is held"])
    }

    func testInvalidCoordinatesNeverReachDevice() async throws {
        let backend = FakeAndroidBackend()
        let connection = try makeConnection(backend)
        for x in [-0.01, 1.01, Double.nan, Double.infinity] {
            do { try await connection.tap(x: x, y: 0.5); XCTFail("Invalid coordinate accepted") } catch {}
        }
        for y in [-1.0, Double.nan] {
            do { try await connection.sendTouch(.began, x: 0.5, y: y); XCTFail("Invalid coordinate accepted") } catch {}
        }
        let calls = await backend.calls
        XCTAssertTrue(calls.isEmpty)
        try await connection.tap(x: 0, y: 1)
        let boundary = await backend.calls
        XCTAssertEqual(boundary.last?.params, ["x": "0.0", "y": "1.0", "owner": "preview"])
    }

    func testTouchRequestsCarryTheSessionOwner() async throws {
        let backend = FakeAndroidBackend()
        let connection = try makeConnection(backend)
        try await connection.sendTouch(.began, x: 0.5, y: 0.5)
        try await connection.sendTouch(.ended, x: 0.5, y: 0.5)
        try await connection.swipe(fromX: 0, fromY: 0, toX: 1, toY: 1, duration: .milliseconds(100))
        try await connection.press([.home], duration: nil)
        await connection.close()
        let calls = await backend.calls
        XCTAssertEqual(calls.map(\.action), ["touch", "touch", "swipe", "press", "release"])
        XCTAssertEqual(calls.map { $0.params["owner"] }, ["preview", "preview", "preview", nil, "preview"])
    }

    func testSeveralFingersReachTheWorkerAsOneRequest() async throws {
        let backend = FakeAndroidBackend()
        let connection = try makeConnection(backend)
        let paths = try TouchPaths([[CGPoint(x: 0.5, y: 0.25), CGPoint(x: 0, y: 1)], [CGPoint(x: 0.75, y: 0.5)]])
        try await connection.touch(along: paths, duration: .milliseconds(400))
        do { try await connection.touch(along: paths, duration: .zero); XCTFail("Invalid duration accepted") } catch {}
        let calls = await backend.calls
        XCTAssertEqual(calls.map(\.action), ["touchPaths"])
        XCTAssertEqual(calls.first?.params, ["paths": "0.5,0.25 0.0,1.0;0.75,0.5", "durationMs": "400", "owner": "preview"])
    }

    func testTextIsSentWholeToTheWorkerAndInvalidTextNeverReachesIt() async throws {
        let backend = FakeAndroidBackend()
        let connection = try makeConnection(backend)
        let pasted = try await connection.typeText("你好 hi\n", target: nil)
        XCTAssertEqual(pasted, .paste)
        let pressed = try await connection.typeText("\n", target: nil)
        XCTAssertEqual(pressed, .keys)
        do {
            _ = try await connection.typeText("a\u{0000}", target: try UISelector(id: "name"))
            XCTFail("invalid text must be rejected before reaching the worker")
        } catch {}
        let calls = await backend.calls
        XCTAssertEqual(calls.map(\.action), ["typeText", "typeText"])
        XCTAssertEqual(calls.map { $0.params["text"] }, ["你好 hi\n", "\n"])
        XCTAssertEqual(calls.first?.params["owner"], "preview")
    }

    /// Selectors resolve against a fresh dump and tap the visible centre of the single match,
    /// in the same display fractions as a coordinate tap.
    func testSelectorsTapTheVisibleCentreOfExactlyOneElement() async throws {
        let tree: [String: Any] = ["coordinateSpace": "display-pixels", "truncated": false, "elements": [
            ["type": "android.widget.EditText", "id": "com.example:id/name", "label": "Name", "enabled": true, "depth": 0,
             "frame": ["x": 100, "y": 200, "width": 400, "height": 100]],
            ["type": "android.widget.Button", "label": "Save", "enabled": true, "depth": 0,
             "frame": ["x": 0, "y": 1900, "width": 1000, "height": 300]],
            ["type": "android.widget.Button", "label": "Delete", "enabled": false, "depth": 0,
             "frame": ["x": 0, "y": 0, "width": 10, "height": 10]],
            ["type": "android.widget.TextView", "label": "Item", "depth": 1, "frame": ["x": 0, "y": 500, "width": 10, "height": 10]],
            ["type": "android.widget.TextView", "label": "Item", "depth": 1, "frame": ["x": 0, "y": 600, "width": 10, "height": 10]],
            ["type": "android.widget.TextView", "label": "Below", "depth": 1, "frame": ["x": 0, "y": 2100, "width": 10, "height": 10]],
        ]]
        let backend = FakeAndroidBackend(responses: ["describeUI": try JSONSerialization.data(withJSONObject: tree)])
        let connection = try AndroidDeviceConnection(display: DisplayInfo(pixelWidth: 1000, pixelHeight: 2000, pointScale: 1),
                                                     owner: "agent") { action, params in
            try await backend.request(action: action, params: params)
        }
        let delivery = try await connection.typeText("hi", target: try UISelector(id: "com.example:id/name"))
        XCTAssertEqual(delivery, .paste)
        try await connection.activate(try UISelector(label: "Save", elementType: "android.widget.Button"))
        for selector in [try UISelector(label: "Item"), try UISelector(label: "Delete"), try UISelector(label: "Below"),
                         try UISelector(label: "Missing")] {
            do {
                try await connection.activate(selector)
                XCTFail("\(selector) must not tap")
            } catch {}
        }
        let calls = await backend.calls
        XCTAssertEqual(calls.map(\.action), ["describeUI", "tap", "typeText", "describeUI", "tap",
                                              "describeUI", "describeUI", "describeUI", "describeUI"])
        let taps = calls.filter { $0.action == "tap" }
        XCTAssertEqual(taps.map { $0.params["x"] }, ["0.3", "0.5"])
        XCTAssertEqual(taps.map { $0.params["y"] }, ["0.125", "0.975"])

        let truncated = UITree(elements: [], truncated: true, coordinateSpace: "display-pixels")
        XCTAssertThrowsError(try AndroidDeviceConnection.tapPoint(for: try UISelector(label: "Save"), in: truncated,
            display: DisplayInfo(pixelWidth: 1000, pixelHeight: 2000, pointScale: 1)))
    }

    func testClipboardIsReadThroughTheWorkerUntilTheSessionCloses() async throws {
        let backend = FakeAndroidBackend(response: Data(#"{"text":"设备上的文字"}"#.utf8))
        let connection = try makeConnection(backend)
        let clipboard = try await connection.clipboard()
        XCTAssertEqual(clipboard, DeviceClipboard(items: [.init(text: "设备上的文字")]))
        await connection.close()
        do {
            _ = try await connection.clipboard()
            XCTFail("a closed session must not read the clipboard")
        } catch {}
        let calls = await backend.calls
        XCTAssertEqual(calls.first?.action, "readClipboard")
        XCTAssertEqual(calls.first?.params["owner"], "preview")
        XCTAssertEqual(calls.filter { $0.action == "readClipboard" }.count, 1)
    }

    func testClipboardTakesTheTextOfAllItemsAndRefusesImagesBeforeAnyRequest() async throws {
        let backend = FakeAndroidBackend()
        let connection = try makeConnection(backend)
        do {
            _ = try await connection.setClipboard(DeviceClipboard(items: [.init(text: "a", image: .init(type: "public.png", data: Data([1])))]))
            XCTFail("an image must not be dropped silently")
        } catch {}
        let refused = await backend.calls
        XCTAssertTrue(refused.isEmpty)
        // Longer than a request line may be.
        let long = String(repeating: "长", count: 40_000)
        let held = try await connection.setClipboard(DeviceClipboard(items: [.init(text: "one"), .init(text: long)]))
        XCTAssertEqual(held, DeviceClipboard(items: [.init(text: "one\n" + long)]))
        let calls = await backend.calls, file = await backend.file
        XCTAssertEqual(calls.map(\.action), ["writeClipboard"])
        XCTAssertEqual(calls.first?.params["owner"], "preview")
        XCTAssertEqual(file, Data(("one\n" + long).utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: calls.first?.params["file"] ?? "/"))
    }

    func testATurnedOffPanelIsLitWhenTheSessionCloses() async throws {
        let backend = FakeAndroidBackend(response: Data(#"{"displayOff":true}"#.utf8))
        let connection = try makeConnection(backend)
        let off = try await connection.setDisplayPanelOff(true)
        XCTAssertTrue(off)
        await connection.close()
        let calls = await backend.calls
        XCTAssertEqual(calls.map(\.action), ["setDisplayPower", "release", "setDisplayPower"])
        XCTAssertEqual(calls.map { $0.params["on"] }, ["false", nil, "true"])
        XCTAssertEqual(calls.first?.params["owner"], "preview")
    }

    func testGestureIsNotRetriedAfterFailure() async throws {
        let backend = FakeAndroidBackend(fail: true)
        let connection = try makeConnection(backend)
        do {
            try await connection.swipe(fromX: 0, fromY: 0, toX: 1, toY: 1, duration: .milliseconds(250))
            XCTFail("Failure did not propagate")
        } catch {}
        let calls = await backend.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.action, "swipe")
        XCTAssertEqual(calls.first?.params["durationMs"], "250")
    }

    func testInvalidDurationAndSiriDoNotReachAndroid() async throws {
        let backend = FakeAndroidBackend()
        let connection = try makeConnection(backend)
        for duration in [Duration.zero, .milliseconds(-1), .seconds(31)] {
            do {
                try await connection.swipe(fromX: 0, fromY: 0, toX: 1, toY: 1, duration: duration)
                XCTFail("Invalid duration accepted")
            } catch {}
        }
        do { try await connection.press([.siri], duration: nil); XCTFail("Siri accepted on Android") } catch {}
        do { try await connection.press([.lock, .siri], duration: nil); XCTFail("Siri accepted on Android") } catch {}
        do { try await connection.press([.action], duration: nil); XCTFail("Action button accepted on Android") } catch {}
        do { try await connection.press([.cameraControl], duration: nil); XCTFail("Camera Control accepted on Android") } catch {}
        let calls = await backend.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testDefaultButtonPressDoesNotRequireKeyDownSupport() async throws {
        let backend = FakeAndroidBackend()
        let connection = try makeConnection(backend)
        try await connection.press([.back], duration: nil)
        try await connection.press([.home], duration: .milliseconds(500))
        try await connection.press([.screenshot], duration: nil)
        try await connection.press([.lock, .volumeDown], duration: nil)
        let calls = await backend.calls
        XCTAssertEqual(calls[0].params, ["button": "back"])
        XCTAssertEqual(calls[1].params, ["button": "home", "durationMs": "500"])
        XCTAssertEqual(calls[2].params, ["button": "screenshot"])
        XCTAssertEqual(calls[3].params, ["button": "lock+volume_down"])
    }

    func testRotationStopsInputButStillAllowsRelease() async throws {
        let backend = try imageBackend(width: 3, height: 2)
        let connection = try makeConnection(backend)
        do { _ = try await connection.screenshot(); XCTFail("Rotated screenshot accepted") } catch {}
        do { try await connection.tap(x: 0.5, y: 0.5); XCTFail("Input after rotation accepted") } catch {}
        try await connection.sendTouch(.ended, x: .nan, y: .nan)
        await connection.close()
        let calls = await backend.calls
        XCTAssertEqual(calls.map(\.action), ["screenshot", "touch", "release"])
        XCTAssertEqual(calls[1].params["phase"], "ended")
    }

    func testScreenshotKeepsNativeDimensions() async throws {
        let connection = try makeConnection(imageBackend(width: 2, height: 3))
        let image = try await connection.screenshot()
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 3)
    }

    private func decodeDevice(_ overrides: [String: Any] = [:]) throws -> DeviceSummary {
        var values: [String: Any] = ["udid": "example-udid", "connection": "usb", "name": "Test phone",
            "productType": "iPhone18,1", "productVersion": "27.0", "state": "ready", "session": "closed"]
        values.merge(overrides) { _, new in new }
        return try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: values))
    }

    private func makeConnection(_ backend: FakeAndroidBackend) throws -> AndroidDeviceConnection {
        try AndroidDeviceConnection(display: DisplayInfo(pixelWidth: 2, pixelHeight: 3, pointScale: 1),
                                    owner: "preview") { action, params in
            try await backend.request(action: action, params: params)
        }
    }

    private func imageBackend(width: Int, height: Int) throws -> FakeAndroidBackend {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let png = try XCTUnwrap(ImageEncoding.png(image))
        let response = try JSONSerialization.data(withJSONObject: ["png": png.base64EncodedString(), "width": width, "height": height])
        return FakeAndroidBackend(response: response)
    }
}

private actor FakeAndroidBackend {
    struct Call: Sendable { let action: String; let params: [String: String] }
    enum Failure: Error { case disconnected }
    private(set) var calls: [Call] = []
    /// What the file of a request held while the request ran.
    private(set) var file: Data?
    private let fail: Bool
    private let response: Data
    private let responses: [String: Data]

    init(fail: Bool = false, response: Data = Data("{}".utf8), responses: [String: Data] = [:]) {
        self.fail = fail
        self.response = response
        self.responses = responses
    }

    func request(action: String, params: [String: String]) throws -> Data {
        calls.append(Call(action: action, params: params))
        if let path = params["file"] { file = try? Data(contentsOf: URL(fileURLWithPath: path)) }
        if fail { throw Failure.disconnected }
        return responses[action] ?? response
    }
}

private actor FailingGestureSender {
    private(set) var phases: [TouchPhase] = []
    private var rejectedBegin = false
    private var rejectedEnd = false

    func send(_ event: QueuedTouch) throws {
        phases.append(event.phase)
        if event.phase == .began && !rejectedBegin {
            rejectedBegin = true
            throw DeviceHubError.daemon(code: "inputNotAllowed", message: "Enable USB debugging security settings")
        }
        if event.phase == .ended && !rejectedEnd {
            rejectedEnd = true
            throw DeviceHubError.daemon(code: "invalidState", message: "No touch is held")
        }
    }
}

private final class CollectedTouchErrors: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func append(_ message: String) {
        lock.lock()
        messages.append(message)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages
    }
}
