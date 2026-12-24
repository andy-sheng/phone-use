import Foundation
@testable import PhoneUseKit
import XCTest

final class HardwareButtonTests: XCTestCase {
    private func device(_ model: String?, platform: String = "ios", connection: String = "usb") throws -> DeviceSummary {
        var values: [String: Any] = ["udid": "one", "name": "Phone", "platform": platform, "connection": connection,
                                     "state": "ready", "session": "open"]
        values["productType"] = model
        return try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: values))
    }

    /// Apple's tech specs list these under External Buttons and Connectors.
    func testModelsOfferTheButtonsTheyHave() throws {
        let models: [(String, action: Bool, camera: Bool, screenshot: Bool)] = [
            ("iPhone14,5", false, false, true),  // iPhone 13
            ("iPhone14,6", false, false, false), // iPhone SE (3rd generation)
            ("iPhone15,4", false, false, true),  // iPhone 15
            ("iPhone16,1", true, false, true),   // iPhone 15 Pro
            ("iPhone17,3", true, true, true),    // iPhone 16
            ("iPhone17,5", true, false, true),   // iPhone 16e
            ("iPhone18,4", true, true, true),    // iPhone Air
            ("iPhone18,5", true, false, true),   // iPhone 17e
            ("iPhone19,2", true, true, true),    // iPhone 18 Pro
            ("iPhone19,4", false, true, true),   // iPhone Duo
            ("iPhone20,1", true, true, true),    // not known yet
            ("iPad16,3", false, false, true),
            ("iPad12,1", false, false, false),   // iPad (9th generation)
        ]
        for (model, action, camera, screenshot) in models {
            let buttons = try device(model).buttons
            XCTAssertEqual(buttons.contains(.action), action, model)
            XCTAssertEqual(buttons.contains(.cameraControl), camera, model)
            XCTAssertEqual(buttons.contains(.screenshot), screenshot, model)
            XCTAssertTrue(Set(buttons).isSuperset(of: [.home, .lock, .volumeUp, .volumeDown, .siri]), model)
            XCTAssertTrue(Set(buttons).isDisjoint(with: [.back, .appSwitch]), model)
        }
        XCTAssertEqual(try device("Pixel 9", platform: "android").buttons,
                       [.back, .home, .appSwitch, .volumeUp, .volumeDown, .lock, .screenshot])
    }

    /// A simulator reports the model's name, and none of them reacts to Camera Control.
    func testSimulatorsOfferTheButtonsTheyReactTo() throws {
        for (model, action, screenshot) in [("iPhone 16", true, true), ("iPhone 17e", true, true), ("iPhone Duo", false, true),
                                            ("iPhone 15", false, true), ("iPhone SE 3rd generation", false, false)] {
            let buttons = try device(model, connection: "simulator").buttons
            XCTAssertEqual(buttons.contains(.action), action, model)
            XCTAssertEqual(buttons.contains(.screenshot), screenshot, model)
            XCTAssertFalse(buttons.contains(.cameraControl), model)
        }
    }

    func testActionButtonIsHeldLongEnoughToRunItsAction() {
        // Checked on an iOS 27.0 simulator: SpringBoard logs the long press 400 ms after the button goes down.
        XCTAssertGreaterThan(HardwareButton.defaultHold([.action]), .milliseconds(400))
        XCTAssertGreaterThan(SimulatorInput.defaultHold([.action]), .milliseconds(400))
        XCTAssertEqual(HardwareButton.action.usage?.page, 0x0B)
        XCTAssertEqual(HardwareButton.action.usage?.code, 0x2D)
        XCTAssertEqual(HardwareButton.cameraControl.usage?.page, 0x90)
        XCTAssertEqual(HardwareButton.cameraControl.usage?.code, 0x21)
    }
}
