import CoreGraphics

/// What a locked iOS frame shows, as far as entering a passcode is concerned.
enum PasscodeScreen {
    /// The complete system keypad.
    case keypad(PasscodeKeypad)
    /// The passcode dots without a readable keypad: the prompt is animating in.
    case appearing
    /// A black frame: the display is asleep.
    case asleep
    /// Anything else, such as the lock screen. A prompt hidden while Face ID scans also looks like this.
    case other

    static func read(_ image: CGImage) throws -> Self {
        let progress = PasscodeDotRow.read(image)
        if let pad = try PasscodeKeypad.read(image, progress: progress) { return .keypad(pad) }
        if progress != nil { return .appearing }
        return isBlack(image) ? .asleep : .other
    }

    /// A sleeping display is captured as solid black; a lock screen always shows its clock.
    static func isBlack(_ image: CGImage) -> Bool {
        let width = 24, height = 52
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn && pixels.allSatisfy { $0 < 12 }
    }
}

/// Brings up the system passcode keypad and returns it once it can take input.
///
/// Each request to show the prompt starts with Face ID: the keypad can flash up, hide while Face ID
/// scans, then animate back in, which takes up to about four seconds on an iPhone 16. A Home press or
/// swipe sent meanwhile dismisses the prompt or restarts the scan, and digits tapped on a keypad that is
/// about to hide or still moving are lost or land on the wrong key. So only one request is outstanding at
/// a time, nothing is sent while any part of the prompt is visible, and a keypad is returned only after
/// frames spanning `Timing.stable` show the same layout with nothing else in between.
struct PasscodePrompt {
    enum Request: String, Sendable { case home, swipe }

    struct Timing {
        /// After waking a sleeping display, before asking it to show the prompt.
        var wake: Duration = .seconds(1)
        /// After a request, before concluding that it did not show the prompt.
        var settle: Duration = .milliseconds(4500)
        /// How long one keypad layout must remain on screen. A capture of the keypad takes about
        /// 0.6 s on an iPhone 16, so this is two consecutive reads; the Face ID flash was gone by the next.
        var stable: Duration = .milliseconds(900)
        var poll: Duration = .milliseconds(150)
        /// The display sleeps about nine seconds after the last input, so leave time to type after this.
        var limit: Duration = .seconds(18)
    }

    struct Outcome {
        var keypad: PasscodeKeypad?
        var sent: [String] = []
    }

    /// Requests that show the prompt on a lock screen that is awake, in order of preference.
    /// iPhone X and later (other than the SE models) have no Home button and reliably show it after a swipe up;
    /// their virtual Home press sometimes only repeats Face ID.
    static func requests(productType: String?) -> [Request] {
        opensWithSwipe(productType) ? [.swipe, .home, .swipe] : [.home, .home, .swipe]
    }

    static func opensWithSwipe(_ productType: String?) -> Bool {
        guard let productType, productType.hasPrefix("iPhone"),
              let major = Int(productType.dropFirst("iPhone".count).prefix(while: \.isNumber)) else { return false }
        if ["iPhone10,3", "iPhone10,6"].contains(productType) { return true }
        return major >= 11 && !["iPhone12,8", "iPhone14,6"].contains(productType)
    }

    var requests: [Request]
    var timing = Timing()
    /// Time already spent waiting for a request the caller sent before presenting.
    var initialQuiet: Duration = .zero
    var observe: () async throws -> PasscodeScreen
    var isLocked: () async throws -> Bool
    var send: (Request) async throws -> Void
    var now: () -> Duration
    var sleep: (Duration) async throws -> Void

    /// Returns no keypad when the device unlocked (for example by Face ID) or the prompt never settled.
    func present() async throws -> Outcome {
        var outcome = Outcome()
        var pending = requests[...]
        var quietUntil = now() + initialQuiet
        var candidate: (pad: PasscodeKeypad, since: Duration)?
        var failures = 0, wakes = 0
        var lastLockCheck: Duration?, lastWake: Duration?
        while now() < timing.limit {
            let screen: PasscodeScreen
            do {
                screen = try await observe()
                failures = 0
            } catch {
                // A single lost capture is common on wireless connections; keep the prompt undisturbed.
                failures += 1
                if failures >= 3 { throw error }
                try await sleep(timing.poll)
                continue
            }
            let time = now()
            switch screen {
            case .keypad(let pad):
                if let candidate, candidate.pad.hasSameLayout(as: pad) {
                    if time - candidate.since >= timing.stable {
                        outcome.keypad = pad
                        return outcome
                    }
                } else {
                    candidate = (pad, time)
                }
                // If the keypad hides for Face ID, wait for it rather than sending another request.
                quietUntil = max(quietUntil, time + timing.settle)
            case .appearing:
                // Keep the candidate: the dots stay visible while the keypad redraws.
                quietUntil = max(quietUntil, time + timing.settle)
            case .asleep:
                // Nothing on a black screen can be interrupted; only give a wake time to light it.
                candidate = nil
                if lastWake.map({ time - $0 >= timing.wake }) ?? true {
                    guard wakes < 3, try await isLocked() else { return outcome }
                    try await send(.home)
                    wakes += 1
                    outcome.sent.append("wake")
                    lastWake = now()
                    quietUntil = now() + timing.wake
                }
            case .other:
                candidate = nil
                if time < quietUntil {
                    // A device without a passcode, or Face ID, may unlock while we wait.
                    if lastLockCheck.map({ time - $0 >= .seconds(1) }) ?? true {
                        lastLockCheck = time
                        guard try await isLocked() else { return outcome }
                    }
                    break
                }
                guard try await isLocked(), let request = pending.popFirst() else { return outcome }
                try await send(request)
                outcome.sent.append(request.rawValue)
                quietUntil = now() + timing.settle
                lastLockCheck = now()
            }
            try await sleep(timing.poll)
        }
        return outcome
    }
}

extension PasscodeKeypad {
    /// Whether two reads place every key at the same position, so the keypad is not moving.
    func hasSameLayout(as other: Self, tolerance: CGFloat = 0.008) -> Bool {
        guard keys.count == other.keys.count, isEmpty == other.isEmpty, progress?.count == other.progress?.count
        else { return false }
        return keys.allSatisfy { digit, point in
            guard let match = other.keys[digit] else { return false }
            return abs(match.x - point.x) <= tolerance && abs(match.y - point.y) <= tolerance
        }
    }
}
