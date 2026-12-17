import AVFoundation
import GameController
import PhoneUseRemote
import SwiftUI
import UIKit

/// Shows the device's H.264 stream and turns one finger, a pointer click or a trackpad scroll into
/// normalized touches on it. Also the keyboard target: typed text and editing keys go to the
/// device, from the on-screen keyboard or, whenever one is attached, a hardware keyboard.
final class VideoSurfaceView: UIView, UIKeyInput, VideoSink, @unchecked Sendable {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    var onTouch: ((RemoteTouchPhase, CGPoint) -> Void)?
    var onText: ((String) -> Void)?
    var onKey: ((RemoteEditingKey) -> Void)?
    var onNeedsKeyFrame: (() -> Void)?
    var onVideoSize: ((CGSize) -> Void)?
    /// ⌘V on a hardware keyboard, or Paste from the edit menu.
    var onPaste: (() -> Void)?
    /// A trackpad's or mouse's secondary click.
    var onSecondaryClick: (() -> Void)?
    /// Whether touches, scrolls and clicks go to the device. While false, as for a device beside
    /// the one input goes to, the first of them only activates this one, like the first click
    /// on an inactive window, and the device gets nothing until it is lifted.
    var receivesInput = true
    /// A touch, scroll or click arrived while `receivesInput` was false.
    var onActivate: (() -> Void)?
#if DEBUG
    var onDebugMetrics: ((Double, Double, Double) -> Void)?
#endif
    /// The keyboard went away on its own, such as with the iPad's hide-keyboard key.
    var onKeyboardDismissed: (() -> Void)?
    /// Shows the on-screen keyboard; with a hardware keyboard attached, iPadOS shows none.
    var wantsKeyboard = false {
        didSet { if wantsKeyboard != oldValue { followResponderWish() } }
    }
    /// Takes a hardware keyboard's keys for the device while one is attached, as a remote desktop
    /// does, without the on-screen keyboard. Only the device that input goes to takes them.
    var capturesHardwareKeyboard = false {
        didSet { if capturesHardwareKeyboard != oldValue { followResponderWish() } }
    }
    private var hardwareKeyboardAttached = GCKeyboard.coalesced != nil {
        didSet { if hardwareKeyboardAttached != oldValue { followResponderWish() } }
    }
    private var wantsFirstResponder: Bool {
        wantsKeyboard || (capturesHardwareKeyboard && hardwareKeyboardAttached)
    }

    private let decoder: VideoDecodePipeline
    private var videoSize = CGSize.zero
    private var activeTouch: UITouch?
    /// Where a trackpad or mouse scroll began, while it drags the device's screen.
    private var scrollStart: CGPoint?
    /// The held arrow key, which repeats like a hardware keyboard's.
    private var repeatingKey: (press: UIPress, task: Task<Void, Never>)?
    private var keyboardObservers: [NSObjectProtocol] = []

    override init(frame: CGRect) {
        let rendererBox = RendererBox()
        decoder = VideoDecodePipeline(rendererBox: rendererBox)
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = false
        displayLayer.videoGravity = .resizeAspect
        rendererBox.renderer = displayLayer.sampleBufferRenderer
        // A hardware keyboard's shortcut bar would only cover the picture.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        setUpPointer()
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            keyboardObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.hardwareKeyboardAttached = GCKeyboard.coalesced != nil }
            })
        }
        decoder.onNeedsKeyFrame = { [weak self] in
            Task { @MainActor in self?.onNeedsKeyFrame?() }
        }
        decoder.onVideoSize = { [weak self] size in
            // Preserve decoder order across a reset and a same-size first frame.
            DispatchQueue.main.async {
                guard let self, size != self.videoSize else { return }
                self.videoSize = size
                self.onVideoSize?(size)
            }
        }
#if DEBUG
        decoder.onMetrics = { [weak self] fps, mbps, decodeMs in
            Task { @MainActor in self?.onDebugMetrics?(fps, mbps, decodeMs) }
        }
#endif
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        keyboardObservers.forEach(NotificationCenter.default.removeObserver)
        repeatingKey?.task.cancel()
    }

    // MARK: Video

    func reset() {
        activeTouch = nil
        scrollStart = nil
        decoder.reset()
    }

    nonisolated func enqueue(_ packet: RemoteVideoPacket) {
        decoder.enqueue(packet)
    }

    /// Keeps the current picture and skips new frames, such as while Picture in Picture is paused.
    func setFrozen(_ frozen: Bool) {
        decoder.setFrozen(frozen)
    }

    // MARK: Touch

    /// The screen inside the view after aspect fitting.
    private var contentRect: CGRect {
        guard videoSize.width > 0, videoSize.height > 0 else { return .zero }
        return AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
    }

    private func normalized(_ touch: UITouch) -> CGPoint? {
        normalized(touch.location(in: self))
    }

    private func normalized(_ point: CGPoint) -> CGPoint? {
        let rect = contentRect
        guard rect.width > 0 else { return nil }
        return CGPoint(x: min(max((point.x - rect.minX) / rect.width, 0), 1),
                       y: min(max((point.y - rect.minY) / rect.height, 0), 1))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // A secondary click is a command of its own, not a touch.
        if event?.buttonMask.contains(.secondary) == true { return }
        guard activeTouch == nil, scrollStart == nil, let touch = touches.first else { return }
        guard receivesInput else {
            onActivate?()
            return
        }
        guard contentRect.contains(touch.location(in: self)), let point = normalized(touch) else { return }
        activeTouch = touch
        onTouch?(.began, point)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = activeTouch, touches.contains(touch), let point = normalized(touch) else { return }
        onTouch?(.moved, point)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = activeTouch, touches.contains(touch) else { return }
        activeTouch = nil
        if let point = normalized(touch) { onTouch?(.ended, point) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesEnded(touches, with: event)
    }

    // MARK: Pointer

    private func setUpPointer() {
        // Two fingers on a trackpad or a mouse wheel; fingers on the screen stay touches.
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []
        addGestureRecognizer(scroll)
        let secondary = UITapGestureRecognizer(target: self, action: #selector(secondaryClicked))
        secondary.buttonMaskRequired = .secondary
        // The button mask says nothing about a finger, so a finger's tap would also count as a
        // secondary click and send Back after every tap.
        secondary.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        addGestureRecognizer(secondary)
    }

    /// A scroll drags the device's screen the same way, like a finger, so lists and pages move
    /// as they would on the device.
    @objc private func scrolled(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            let start = pan.location(in: self)
            guard activeTouch == nil else { return }
            guard receivesInput else {
                onActivate?()
                return
            }
            guard contentRect.contains(start), let point = normalized(start) else { return }
            scrollStart = start
            onTouch?(.began, point)
        case .changed:
            guard let start = scrollStart, let point = normalized(start + pan.translation(in: self)) else { return }
            onTouch?(.moved, point)
        case .ended, .cancelled, .failed:
            guard let start = scrollStart else { return }
            scrollStart = nil
            if let point = normalized(start + pan.translation(in: self)) { onTouch?(.ended, point) }
        default:
            break
        }
    }

    @objc private func secondaryClicked() {
        guard receivesInput else {
            onActivate?()
            return
        }
        onSecondaryClick?()
    }

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { wantsFirstResponder }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { followResponderWish() }
    }

    /// SwiftUI sets the wishes while it updates its view graph. Changing the first responder there
    /// makes the hosting view read that graph again, a cycle that hangs the app, so follow the
    /// latest wish once the update has finished.
    private func followResponderWish() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.wantsFirstResponder {
                if !self.isFirstResponder, self.window != nil { _ = self.becomeFirstResponder() }
            } else if self.isFirstResponder {
                _ = self.resignFirstResponder()
            }
        }
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned && wantsKeyboard {
            wantsKeyboard = false
            onKeyboardDismissed?()
        }
        return resigned
    }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    // Keys go to the device like a hardware keyboard, and its own input method composes them. A
    // composing keyboard such as Pinyin never calls `insertText` on a plain `UIKeyInput` view.
    var keyboardType: UIKeyboardType = .asciiCapable
    var returnKeyType: UIReturnKeyType = .default

    override var textInputMode: UITextInputMode? {
        UITextInputMode.activeInputModes.first { $0.primaryLanguage?.hasPrefix("en") == true } ?? super.textInputMode
    }

    func insertText(_ text: String) {
        switch text {
        case "\n": onKey?(.enter)
        case "\t": onKey?(.tab)
        default: onText?(text)
        }
    }

    func deleteBackward() {
        onKey?(.backspace)
    }

    /// Hardware keys that type no text. Shortcuts with ⌘, ⌃ or ⌥ go on to the app's menus.
    private static let editingKeys: [UIKeyboardHIDUsage: RemoteEditingKey] = [
        .keyboardLeftArrow: .left, .keyboardRightArrow: .right, .keyboardUpArrow: .up, .keyboardDownArrow: .down,
        .keyboardEscape: .escape,
    ]

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard isFirstResponder, let key = press.key, let editing = Self.editingKeys[key.keyCode],
                  key.modifierFlags.isDisjoint(with: [.command, .control, .alternate]) else {
                unhandled.insert(press)
                continue
            }
            onKey?(editing)
            if editing != .escape { repeatKey(editing, while: press) }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesEnded(endRepeating(presses), with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesCancelled(endRepeating(presses), with: event)
    }

    private func repeatKey(_ key: RemoteEditingKey, while press: UIPress) {
        repeatingKey?.task.cancel()
        let task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(400))
                while true {
                    self?.onKey?(key)
                    try await Task.sleep(for: .milliseconds(60))
                }
            } catch {
                // The key went up.
            }
        }
        repeatingKey = (press, task)
    }

    /// The presses that were not held editing keys, for the responder chain.
    private func endRepeating(_ presses: Set<UIPress>) -> Set<UIPress> {
        if let repeatingKey, presses.contains(repeatingKey.press) {
            repeatingKey.task.cancel()
            self.repeatingKey = nil
        }
        return presses.filter { press in
            guard let key = press.key, Self.editingKeys[key.keyCode] != nil else { return true }
            return !key.modifierFlags.isDisjoint(with: [.command, .control, .alternate])
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return onPaste != nil && UIPasteboard.general.hasStrings }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        onPaste?()
    }
}

private func + (point: CGPoint, offset: CGPoint) -> CGPoint {
    CGPoint(x: point.x + offset.x, y: point.y + offset.y)
}

/// Hosts `VideoSurfaceView` in SwiftUI and connects it to one shown device. Touching it sends
/// input to that device; while another device takes input, the first touch only switches to it.
struct VideoSurface: UIViewRepresentable {
    let connection: MacConnection
    let deviceID: String
    /// Picture in Picture shows this surface; only one surface may have it.
    var pictureInPicture: PictureInPicture?
    /// Whether typed keys go to this device.
    var keyboard: Binding<Bool>
    var videoSize: Binding<CGSize>
    /// Whether an attached hardware keyboard types on this device: the one input goes to.
    var capturesHardwareKeyboard = true
    /// Whether touches go to this device: the one input goes to.
    var receivesInput = true

    final class Coordinator {
        var pictureInPicture: PictureInPicture?
        var connection: MacConnection?
        var deviceID = ""
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> VideoSurfaceView {
        let view = VideoSurfaceView()
        connection.setVideo(view, for: deviceID)
        context.coordinator.connection = connection
        context.coordinator.deviceID = deviceID
        context.coordinator.pictureInPicture = pictureInPicture
        pictureInPicture?.attach(view.displayLayer) { [weak view] in view?.setFrozen($0) }
        let deviceID = deviceID
        view.onTouch = { [weak connection] phase, point in
            if phase == .began { connection?.focus(deviceID) }
            connection?.send(.touch(phase, x: Double(point.x), y: Double(point.y)))
        }
        view.onText = { [weak connection] in connection?.send(.text($0)) }
        view.onKey = { [weak connection] in connection?.send(.key($0)) }
        view.onPaste = { [weak connection] in
            connection?.focus(deviceID)
            connection?.pasteToDevice()
        }
        view.onSecondaryClick = { [weak connection] in connection?.secondaryClick(on: deviceID) }
        view.onActivate = { [weak connection] in connection?.focus(deviceID) }
        view.onNeedsKeyFrame = { [weak connection] in connection?.requestKeyFrame() }
#if DEBUG
        view.onDebugMetrics = { [weak connection] fps, mbps, decodeMs in
            guard connection?.screen?.deviceID == deviceID else { return }
            connection?.updateDebugVideo(fps: fps, bitrateMbps: mbps, decodeMs: decodeMs)
        }
#endif
        let size = videoSize, keyboard = keyboard
        view.onVideoSize = { [weak connection] in
            size.wrappedValue = $0
            connection?.noteVideoSize($0, of: deviceID)
        }
        view.onKeyboardDismissed = { keyboard.wrappedValue = false }
        return view
    }

    func updateUIView(_ view: VideoSurfaceView, context: Context) {
        view.wantsKeyboard = keyboard.wrappedValue
        view.capturesHardwareKeyboard = capturesHardwareKeyboard
        view.receivesInput = receivesInput
    }

    static func dismantleUIView(_ view: VideoSurfaceView, coordinator: Coordinator) {
        view.wantsKeyboard = false
        view.capturesHardwareKeyboard = false
        coordinator.pictureInPicture?.detach(view.displayLayer)
        coordinator.connection?.removeVideo(view, for: coordinator.deviceID)
    }
}

/// Holds the layer's `AVSampleBufferVideoRenderer` once the view is initialized.
private final class RendererBox: @unchecked Sendable {
    var renderer: AVSampleBufferVideoRenderer?
}

/// Feeds `AVSampleBufferVideoRenderer` on a dedicated `.userInteractive` serial queue so video
/// never contends with SwiftUI or touch handling, and debounces keyframe recovery to prevent
/// keyframe storms during transient bursts.
private final class VideoDecodePipeline: @unchecked Sendable {
    private let queue = DispatchQueue(label: "cn.andysheng.phoneuse.mobile.video", qos: .userInteractive)
    private let rendererBox: RendererBox
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    private var waitingForKeyFrame = true
    private var lastVideoSize = CGSize.zero
    private var lastKeyFrameRequest: ContinuousClock.Instant?
    private var frozen = false
#if DEBUG
    private var metricWindowStart: ContinuousClock.Instant?
    private var metricFrames = 0
    private var metricBytes = 0
    private var metricDecodeMs = 0.0
    var onMetrics: (@Sendable (Double, Double, Double) -> Void)?
#endif

    var onNeedsKeyFrame: (@Sendable () -> Void)?
    var onVideoSize: (@Sendable (CGSize) -> Void)?

    init(rendererBox: RendererBox) {
        self.rendererBox = rendererBox
    }

    func reset() {
        queue.async { [self] in
            rendererBox.renderer?.flush(removingDisplayedImage: true, completionHandler: nil)
            format = nil
            parameterSets = []
            waitingForKeyFrame = true
            lastVideoSize = .zero
            onVideoSize?(.zero)
            lastKeyFrameRequest = nil
#if DEBUG
            metricWindowStart = nil
            metricFrames = 0
            metricBytes = 0
            metricDecodeMs = 0
#endif
        }
    }

    func setFrozen(_ frozen: Bool) {
        queue.async { [self] in
            guard self.frozen != frozen else { return }
            self.frozen = frozen
            guard !frozen else { return }
            // The skipped frames leave nothing to predict from; ask now, past the debounce.
            lastKeyFrameRequest = nil
            requestKeyFrame()
        }
    }

    func enqueue(_ packet: RemoteVideoPacket) {
        queue.sync {
#if DEBUG
            let started = ContinuousClock.now
#endif
            guard !frozen, let renderer = rendererBox.renderer else { return }
            if !packet.parameterSets.isEmpty && packet.parameterSets != parameterSets {
                guard let next = H264Samples.format(from: packet.parameterSets) else { return requestKeyFrame() }
                format = next
                parameterSets = packet.parameterSets
            }
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
                if !packet.key { return requestKeyFrame() }
            }
            if waitingForKeyFrame {
                guard packet.key else { return }
                waitingForKeyFrame = false
            }
            if !renderer.isReadyForMoreMediaData {
                if packet.key {
                    renderer.flush()
                } else {
                    // Hardware decode on iPhone completes in ~1 ms; wait briefly for transient TCP
                    // bursts instead of immediately dropping the stream and forcing a keyframe stall.
                    var ready = false
                    for _ in 0..<4 {
                        usleep(1000)
                        if renderer.isReadyForMoreMediaData { ready = true; break }
                    }
                    if !ready {
                        renderer.flush()
                        return requestKeyFrame()
                    }
                }
            }
            guard let format, let sample = H264Samples.sample(packet.nalUnits, format: format, isKey: packet.key) else {
                return requestKeyFrame()
            }
            renderer.enqueue(sample)
#if DEBUG
            let now = ContinuousClock.now
            let decodeDuration = now - started
            let decodeMs = Double(decodeDuration.components.seconds) * 1000.0
                + Double(decodeDuration.components.attoseconds) / 1e15
            if metricWindowStart == nil { metricWindowStart = now }
            metricFrames += 1
            metricBytes += packet.nalUnits.count
            metricDecodeMs += decodeMs
            if let windowStart = metricWindowStart {
                let elapsed = now - windowStart
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                if seconds >= 0.5 {
                    let fps = Double(metricFrames) / seconds
                    let mbps = (Double(metricBytes) * 8.0 / 1_000_000.0) / seconds
                    let avgDecode = metricDecodeMs / Double(max(1, metricFrames))
                    metricWindowStart = now
                    metricFrames = 0
                    metricBytes = 0
                    metricDecodeMs = 0
                    onMetrics?(fps, mbps, avgDecode)
                }
            }
#endif
            let size = CGSize(width: packet.width, height: packet.height)
            if size != lastVideoSize {
                lastVideoSize = size
                onVideoSize?(size)
            }
        }
    }

    private func requestKeyFrame() {
        waitingForKeyFrame = true
        let now = ContinuousClock.now
        if let last = lastKeyFrameRequest, now - last < .milliseconds(350) { return }
        lastKeyFrameRequest = now
        onNeedsKeyFrame?()
    }
}
