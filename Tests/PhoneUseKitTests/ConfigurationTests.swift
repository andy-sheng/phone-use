import Foundation
import XCTest
@testable import PhoneUseKit

final class ConfigurationTests: XCTestCase {
    func testPhoneUseUsesItsOwnLocations() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let configuration = PhoneUseConfiguration.phoneUse
        XCTAssertEqual(configuration.supportDirectory.path, "\(home)/Library/Application Support/PhoneUse")
        XCTAssertEqual(configuration.logDirectory.path, "\(home)/Library/Logs/PhoneUse")
        XCTAssertEqual(configuration.displayName, "PhoneUse")
    }

    func testApplicationsGetSeparateDaemonState() {
        let other = PhoneUseConfiguration.application(identifier: "com.example.other", displayName: "Other")
        XCTAssertNotEqual(other.supportDirectory, PhoneUseConfiguration.phoneUse.supportDirectory)
        XCTAssertTrue(other.supportDirectory.path.hasSuffix("Application Support/com.example.other"))
        XCTAssertTrue(other.logDirectory.path.hasSuffix("Logs/com.example.other"))
    }

    func testHelpersInheritTheParentsIdentity() {
        let parent = PhoneUseConfiguration.application(identifier: "dev.example.parent", displayName: "Parent")
        let inherited = PhoneUseConfiguration.inherited(from: parent.environment)
        XCTAssertEqual(inherited, parent)
        XCTAssertNil(PhoneUseConfiguration.inherited(from: [:]))
    }

    func testOnlyPhoneUseHibernatesSimulatorsByDefault() {
        XCTAssertTrue(PhoneUseConfiguration.phoneUse.simulatorSnapshots)
        XCTAssertEqual(PhoneUseConfiguration.inherited(from: PhoneUseConfiguration.phoneUse.environment)?.simulatorSnapshots, true)
        XCTAssertFalse(PhoneUseConfiguration.application(identifier: "dev.example.other", displayName: "Other").simulatorSnapshots)
    }

    func testInheritedIdentityFillsMissingValues() {
        let inherited = PhoneUseConfiguration.inherited(from: ["PHONEUSE_HOME": "/tmp/kit-home"])
        XCTAssertEqual(inherited?.logDirectory.path, "/tmp/kit-home/Logs")
        XCTAssertEqual(inherited?.displayName, "kit-home")
    }

    func testSocketLivesInTheSupportDirectory() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["PHONEUSE_SOCKET"] != nil, "socket overridden")
        let configuration = PhoneUseConfiguration(supportDirectory: URL(fileURLWithPath: "/tmp/kit"),
                                                  logDirectory: URL(fileURLWithPath: "/tmp/kit/Logs"),
                                                  displayName: "Kit")
        XCTAssertEqual(configuration.socketPath, "/tmp/kit/devicehubd.sock")
    }
}
