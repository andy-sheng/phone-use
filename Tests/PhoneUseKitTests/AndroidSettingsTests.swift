import Foundation
import XCTest
@testable import PhoneUseKit

final class AndroidSettingsTests: XCTestCase {
    func testAppearanceReadsTheDeviceSettingsWithTheirDefaults() {
        let unset = AndroidSettings.appearance(from: """
            night=Night mode: no
            computed=
            font_scale=null
            animator=null
            contrast=null
            daltonizer_enabled=null
            daltonizer=null
            layout=
            """)
        XCTAssertEqual(unset.style, .light)
        XCTAssertEqual(unset.textSize, .large, "Android's default scale is iOS's default size")
        XCTAssertEqual(unset.reduceMotion, false)
        XCTAssertEqual(unset.increaseContrast, false)
        XCTAssertNil(unset.colorFilter)
        XCTAssertEqual(unset.supportedColorFilters, [.grayscale, .deuteranopia, .protanopia, .tritanopia])
        XCTAssertEqual(unset.showBorders, false)
        XCTAssertNil(unset.reduceTransparency)
        XCTAssertNil(unset.liquidGlassOpacity)

        let changed = AndroidSettings.appearance(from: """
            night=Night mode: auto
            computed= mWaitForDeviceInactive=false mComputedNightMode=true customStart=22:00 mCarModeEnableFlags=0
            font_scale=1.3
            animator=0.0
            contrast=1
            daltonizer_enabled=1
            daltonizer=12
            layout=true
            """)
        XCTAssertEqual(changed.style, .dark, "automatic night mode reports what the device shows")
        XCTAssertEqual(changed.textSize, .extraExtraLarge)
        XCTAssertEqual(changed.reduceMotion, true)
        XCTAssertEqual(changed.increaseContrast, true)
        XCTAssertEqual(changed.colorFilter, .protanopia)
        XCTAssertEqual(changed.showBorders, true)

        XCTAssertEqual(AndroidSettings.appearance(from: "font_scale=1.07").textSize, .large, "a custom scale reads as the nearest size")
        XCTAssertNil(AndroidSettings.appearance(from: "daltonizer_enabled=0\ndaltonizer=0").colorFilter)
        XCTAssertNil(AndroidSettings.appearance(from: "").style)
        // Read from an Android 15 phone: other fields on the line are true while night mode is off.
        XCTAssertEqual(AndroidSettings.appearance(from: """
            night=Night mode: custom
            computed= mWaitForDeviceInactive=true mComputedNightMode=false customStart=22:00 mEnableCarDockLaunch=true
            """).style, .light)
    }

    func testChangesBecomeTheShellCommandsSettingsWouldRun() throws {
        XCTAssertEqual(try AndroidSettings.script(for: .style(.dark)), "cmd uimode night yes")
        XCTAssertEqual(try AndroidSettings.script(for: .textSize(.extraLarge)), "settings put system font_scale 1.15")
        XCTAssertEqual(try AndroidSettings.script(for: .reduceMotion(true)),
                       "settings put global window_animation_scale 0; settings put global transition_animation_scale 0; settings put global animator_duration_scale 0")
        XCTAssertEqual(try AndroidSettings.script(for: .increaseContrast(false)), "settings put secure high_text_contrast_enabled 0")
        XCTAssertEqual(try AndroidSettings.script(for: .colorFilter(.grayscale)),
                       "settings put secure accessibility_display_daltonizer 0; settings put secure accessibility_display_daltonizer_enabled 1")
        XCTAssertEqual(try AndroidSettings.script(for: .colorFilter(nil)), "settings put secure accessibility_display_daltonizer_enabled 0")
        XCTAssertEqual(try AndroidSettings.script(for: .showBorders(true)),
                       "setprop debug.layout true; service call activity 1599295570 > /dev/null")
        for change: DeviceSettings.AppearanceChange in [.reduceTransparency(true), .liquidGlassOpacity(0.5), .tintedLiquidGlass(true)] {
            XCTAssertThrowsError(try AndroidSettings.script(for: change))
        }
        // Every size the panel and MCP offer reads back as itself, except the largest accessibility
        // sizes, which Android caps at 2.0.
        for size in DeviceSettings.TextSize.allCases {
            let scale = try XCTUnwrap(AndroidSettings.fontScales.first { $0.0 == size }?.1)
            let read = try XCTUnwrap(AndroidSettings.appearance(from: "font_scale=\(scale)").textSize)
            XCTAssertEqual(scale, AndroidSettings.fontScales.first { $0.0 == read }?.1)
            if DeviceSettings.TextSize.standard.contains(size) { XCTAssertEqual(read, size) }
        }
    }

    func testURLsReachTheDeviceShellAsOneQuotedArgument() throws {
        XCTAssertEqual(AndroidSettings.openURLScript("myapp://item/1?a=1&b='x'"),
                       #"am start -a android.intent.action.VIEW -d 'myapp://item/1?a=1&b='\''x'\'''"#)
        XCTAssertThrowsError(try SimulatorDeveloperAction.openURL("myapp://a\nreboot").validate())
        // Demo commands sent before SystemUI sees the setting are dropped, so the first run waits for it.
        let demo = AndroidSettings.demoStatusBarScript
        let allowed = try XCTUnwrap(demo.range(of: "settings put global sysui_demo_allowed 1; sleep 1"))
        let enter = try XCTUnwrap(demo.range(of: "-e command enter > /dev/null"))
        XCTAssertLessThan(allowed.upperBound, enter.lowerBound)
        XCTAssertTrue(demo.contains("-e command clock -e hhmm 0941 > /dev/null"))
    }

    func testManagementOffersAdbActionsForReadyDevicesOnly() throws {
        let phone = try device("android:R5CT", version: "14")
        XCTAssertEqual(AndroidDeviceManagement.availableActions(for: phone), [.restart, .collectBugReport])
        XCTAssertEqual(AndroidDeviceManagement.availableActions(for: try device("android:emulator-5554", version: "15")),
                       [.restart, .collectBugReport, .shutDown, .showInFinder])
        XCTAssertEqual(AndroidDeviceManagement.availableActions(for: try device("android:old", version: "6.0")), [.restart],
                       "bug report zips need Android 7")
        XCTAssertEqual(AndroidDeviceManagement.availableActions(for: try device("android:R5CT", state: "unauthorized")), [])
        XCTAssertEqual(AndroidDeviceManagement.availableActions(for: try device("avd:Pixel_9")), [])
    }

    func testAVDFolderComesFromItsIniFileOrSitsBesideIt() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let avdHome = home.appendingPathComponent(".android/avd")
        let elsewhere = home.appendingPathComponent("Disks/Pixel.avd")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: avdHome.appendingPathComponent("Tablet.avd"), withIntermediateDirectories: true)
        try "avd.ini.encoding=UTF-8\npath=\(elsewhere.path)\n".write(to: avdHome.appendingPathComponent("Pixel.ini"), atomically: true, encoding: .utf8)
        XCTAssertEqual(AndroidDeviceManagement.avdDirectory(name: "Pixel", environment: [:], home: home.path)?.path, elsewhere.path)
        XCTAssertEqual(AndroidDeviceManagement.avdDirectory(name: "Tablet", environment: [:], home: home.path)?.lastPathComponent, "Tablet.avd")
        XCTAssertNil(AndroidDeviceManagement.avdDirectory(name: "Missing", environment: [:], home: home.path))
        XCTAssertNil(AndroidDeviceManagement.avdDirectory(name: "../Pixel", environment: [:], home: home.path))
    }

    private func device(_ udid: String, version: String = "", state: String = "ready") throws -> DeviceSummary {
        try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": udid, "platform": "android", "connection": "usb", "name": "Android", "productVersion": version,
            "state": state, "session": "closed",
        ]))
    }
}
