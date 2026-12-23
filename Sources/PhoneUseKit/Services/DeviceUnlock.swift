import Foundation

public enum DeviceUnlockResult: String, Sendable {
    case unlocked, alreadyUnlocked = "already_unlocked"
    case noPasscodeRequired = "no_passcode_required"
    case needsUserUnlock = "needs_user_unlock"
    case needsPasscode = "needs_saved_pin"
    case unconfirmed = "unlock_unconfirmed"
}

public struct DeviceLockStatus: Sendable {
    public enum State: String, Sendable { case locked, unlocked, unknown }
    public let state: State
    public let passcodeRequired: Bool?
    public let unlockedSinceBoot: Bool?

    public init(_ state: State, passcodeRequired: Bool? = nil, unlockedSinceBoot: Bool? = nil) {
        self.state = state
        self.passcodeRequired = passcodeRequired
        self.unlockedSinceBoot = unlockedSinceBoot
    }

    init(physicalInfo: [String: Any]) {
        let required = physicalInfo["passcodeRequired"] as? Bool
        let sinceBoot = physicalInfo["unlockedSinceBoot"] as? Bool
        self.init(required == true || sinceBoot == false ? .locked : .unknown,
                  passcodeRequired: required, unlockedSinceBoot: sinceBoot)
    }
}

/// What a device's own screen shows: whether the lock screen is up and the display is on.
public struct DeviceScreenState: Equatable, Sendable {
    public let lock: DeviceLockStatus.State
    /// `nil` when the platform does not say; only Android reports it.
    public let displayOn: Bool?

    public init(lock: DeviceLockStatus.State, displayOn: Bool? = nil) {
        self.lock = lock
        self.displayOn = displayOn
    }
}

extension DeviceSummary {
    /// Keychain account shared by the settings panel and unlock requests.
    func unlockCredentialID(androidUser: String) -> String { "\(id):user:\(androidUser)" }

    public func unlockCredentialID() async throws -> String {
        guard isAndroid else { return id }
        let user = try await DeviceHub.shared.daemon().androidUnlockIdentity(id)
        return unlockCredentialID(androidUser: user)
    }

    func physicalLockStatus() async throws -> DeviceLockStatus {
        let info = try await DeviceCtl.run(["device", "info", "lockState", "--device", deviceIdentifier], timeout: 5)
        return DeviceLockStatus(physicalInfo: info)
    }

    func simulatorScreenLocked() async throws -> Bool {
        guard let developer = SimulatorTools.developerDirectory() else {
            throw DeviceHubError.capabilityUnavailable(L("Xcode simulator tools"))
        }
        let name = "com.apple.springboard.lockstate"
        let output = try await SimulatorTools.simctl(["spawn", deviceIdentifier, "notifyutil", "-g", name],
                                                    developerDirectory: developer, timeout: .seconds(5))
        let fields = output.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, fields[0] == Substring(name), let value = UInt64(fields[1]) else {
            throw DeviceHubError.serviceFailed(L("Cannot read the simulator lock state"))
        }
        return value != 0
    }
}

/// Only the app owns credentials. Obtain the PIN before locating the keypad so Keychain latency cannot stale the coordinates.
extension DeviceSession {
    public static let didUnlockNotification = Notification.Name("PhoneUseKit.deviceDidUnlock")

    public func unlock(takePIN: @Sendable (String) async throws -> String?) async throws -> DeviceUnlockResult {
        let fields = ["device": Diagnostics.deviceID(device.udid), "platform": device.platform.rawValue,
                      "connection": device.connection, "os": device.productVersion ?? "",
                      "model": device.productType ?? ""]
        // Reading an iOS passcode keypad needs Vision's text models. Load them while the lock
        // state and the Keychain are read.
        if !device.isAndroid { PasscodeKeypad.prepareTextModels() }
        let result = try await Diagnostics.operation("device.unlock", fields) {
            let result: DeviceUnlockResult
            if device.isAndroid { result = try await unlockAndroid(takePIN: takePIN) }
            else if device.isSimulator { result = try await unlockSimulator { try await takePIN(self.device.id) } }
            else { result = try await unlockPhone { try await takePIN(self.device.id) } }
            Diagnostics.record("device.unlock.result", fields.merging(["result": result.rawValue]) { $1 })
            return result
        }
        if result == .unlocked || result == .alreadyUnlocked {
            await MainActor.run {
                NotificationCenter.default.post(name: Self.didUnlockNotification, object: self.device.id)
            }
        }
        return result
    }

    private func unlockSimulator(takePIN: @Sendable () async throws -> String?) async throws -> DeviceUnlockResult {
        func isLocked() async throws -> Bool { try await device.simulatorScreenLocked() }
        guard try await isLocked() else { return .alreadyUnlocked }
        try await press(.home)
        try await Task.sleep(for: .milliseconds(650))
        if try await isLocked() {
            try await swipe(fromX: 0.5, fromY: 0.99, toX: 0.5, toY: 0.28)
        }
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(250))
            if try await !isLocked() { return .unlocked }
        }
        // The swipe above is the first request; wait for its prompt before trying again.
        return try await PasscodeKeypad.unlock(isLocked: isLocked, locate: {
            try await self.presentKeypad(requests: [.swipe, .home], initialQuiet: .seconds(2), isLocked: isLocked)
        }, takePIN: takePIN, tap: tapPasscodeKey)
    }

    private func unlockPhone(takePIN: @Sendable () async throws -> String?) async throws -> DeviceUnlockResult {
        func state() async throws -> (requiresPIN: Bool, firstUnlock: Bool) {
            let status = try await device.physicalLockStatus()
            guard let required = status.passcodeRequired, let sinceBoot = status.unlockedSinceBoot else {
                throw DeviceHubError.serviceFailed(L("Cannot determine the device passcode state"))
            }
            return (required, sinceBoot)
        }
        let initial = try await state()
        guard initial.firstUnlock else { return .needsUserUnlock }
        if !initial.requiresPIN {
            guard let screenState = try await physicalScreenLock() else { return .noPasscodeRequired }
            guard screenState else { return .alreadyUnlocked }
        }
        func isLocked() async throws -> Bool {
            if try await state().requiresPIN { return true }
            return try await physicalScreenLock() ?? false
        }
        let requests = PasscodePrompt.requests(productType: device.productType)
        func presentKeypad() async throws -> PasscodeKeypad? {
            try await self.presentKeypad(requests: requests, isLocked: isLocked)
        }
        if !initial.requiresPIN {
            _ = try await presentKeypad()
            guard try await isLocked() else { return .unlocked }
            guard try await state().requiresPIN else { return .needsUserUnlock }
        }
        return try await PasscodeKeypad.unlock(isLocked: isLocked,
            locate: presentKeypad, takePIN: takePIN, tap: tapPasscodeKey)
    }

    private func presentKeypad(requests: [PasscodePrompt.Request], initialQuiet: Duration = .zero,
                               isLocked: @escaping () async throws -> Bool) async throws -> PasscodeKeypad? {
        let clock = ContinuousClock()
        // A model compile takes longer than the prompt's whole time limit. Finish it before
        // the first frame is read so it cannot use up that time.
        let modelWait = await clock.measure { await PasscodeKeypad.prepareTextModels().value }
        try Task.checkCancellation()
        let start = clock.now
        let prompt = PasscodePrompt(requests: requests, initialQuiet: initialQuiet,
            observe: { try await self.passcodeScreen() }, isLocked: isLocked,
            send: { request in
                switch request {
                case .home: try await self.press(.home)
                case .swipe:
                    let fromY = self.device.isSimulator ? 0.99 : 0.96
                    try await self.swipe(fromX: 0.5, fromY: fromY, toX: 0.5, toY: 0.22, duration: .milliseconds(220))
                }
            },
            now: { clock.now - start }, sleep: { try await Task.sleep(for: $0) })
        let outcome = try await prompt.present()
        Diagnostics.record("device.unlock.keypad", ["device": Diagnostics.deviceID(device.udid),
            "found": String(outcome.keypad != nil), "requests": outcome.sent.joined(separator: ","),
            "elapsed_ms": String(Int((clock.now - start).timeInterval * 1000)),
            "model_wait_ms": String(Int(modelWait.timeInterval * 1000))])
        return outcome.keypad
    }

    private func passcodeScreen() async throws -> PasscodeScreen {
        let image = try await screenshot(replyTimeout: .seconds(3))
        // Physical HID uses native portrait coordinates. Ignore a rotated capture with a
        // different aspect; the simulator adapter already maps its displayed orientation.
        if !device.isSimulator {
            let aspect = Double(image.width) / Double(image.height)
            guard abs(aspect - display.pixelWidth / display.pixelHeight) < 0.01 else { return .other }
        }
        return try PasscodeScreen.read(image)
    }

    public static func validUnlockPIN(_ pin: String) -> Bool {
        [4, 6].contains(pin.utf8.count) && pin.utf8.allSatisfy { (48...57).contains($0) }
    }
}
