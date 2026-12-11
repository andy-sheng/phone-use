import AVFoundation
import PhoneUseRemote
import SwiftUI
import UIKit

/// Shows the device's H.264 stream and turns one finger into normalized touches on it. Also the
/// keyboard target: typed text and editing keys go to the device.
final class VideoSurfaceView: UIView, UIKeyInput, VideoSink {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    var onTouch: ((RemoteTouchPhase, CGPoint) -> Void)?
    var onText: ((String) -> Void)?
    var onKey: ((RemoteEditingKey) -> Void)?
    var onNeedsKeyFrame: (() -> Void)?
    var onVideoSize: ((CGSize) -> Void)?
    /// The keyboard went away on its own, such as with the iPad's hide-keyboard key.
    var onKeyboardDismissed: (() -> Void)?
    var wantsKeyboard = false {
        didSet {
            guard wantsKeyboard != oldValue else { return }
            if wantsKeyboard { _ = becomeFirstResponder() } else if isFirstResponder { _ = resignFirstResponder() }
        }
    }

    private var format: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    private var waitingForKeyFrame = true
    private var videoSize = CGSize.zero
    private var activeTouch: UITouch?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = false
        displayLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Video

    func reset() {
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        format = nil
        parameterSets = []
        waitingForKeyFrame = true
    }

    func enqueue(_ packet: RemoteVideoPacket) {
        if !packet.parameterSets.isEmpty && packet.parameterSets != parameterSets {
            guard let next = Self.format(from: packet.parameterSets) else { return requestKeyFrame() }
            format = next
            parameterSets = packet.parameterSets
        }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
            return requestKeyFrame()
        }
        if waitingForKeyFrame {
            guard packet.key else { return }
            waitingForKeyFrame = false
        }
        if !renderer.isReadyForMoreMediaData {
            // Decoding fell behind. Queued frames only add delay: skip to the next key frame.
            guard packet.key else { return requestKeyFrame() }
            renderer.flush()
        }
        guard let format, let sample = Self.sample(packet.nalUnits, format: format) else { return requestKeyFrame() }
        renderer.enqueue(sample)
        let size = CGSize(width: packet.width, height: packet.height)
        if size != videoSize {
            videoSize = size
            onVideoSize?(size)
        }
    }

    private func requestKeyFrame() {
        waitingForKeyFrame = true
        onNeedsKeyFrame?()
    }

    private static func format(from sets: [Data]) -> CMVideoFormatDescription? {
        guard sets.count >= 2 else { return nil }
        let buffers = sets.map { set -> UnsafeMutableBufferPointer<UInt8> in
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: set.count)
            _ = buffer.initialize(from: set)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0.baseAddress!) }
        let sizes = buffers.map(\.count)
        var format: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
            nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        return status == noErr ? format : nil
    }

    private static func sample(_ units: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: units.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: units.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = units.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: units.count)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = units.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        // Live video: show each frame as it arrives instead of scheduling it.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    // MARK: Touch

    /// The screen inside the view after aspect fitting.
    private var contentRect: CGRect {
        guard videoSize.width > 0, videoSize.height > 0 else { return .zero }
        return AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
    }

    private func normalized(_ touch: UITouch) -> CGPoint? {
        let rect = contentRect
        guard rect.width > 0 else { return nil }
        let point = touch.location(in: self)
        return CGPoint(x: min(max((point.x - rect.minX) / rect.width, 0), 1),
                       y: min(max((point.y - rect.minY) / rect.height, 0), 1))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard activeTouch == nil, let touch = touches.first, contentRect.contains(touch.location(in: self)),
              let point = normalized(touch) else { return }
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

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { wantsKeyboard }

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
        if text == "\n" { onKey?(.enter) } else { onText?(text) }
    }

    func deleteBackward() {
        onKey?(.backspace)
    }
}

/// Hosts `VideoSurfaceView` in SwiftUI and connects it to the session.
struct VideoSurface: UIViewRepresentable {
    let connection: MacConnection
    @Binding var keyboard: Bool
    @Binding var videoSize: CGSize

    func makeUIView(context: Context) -> VideoSurfaceView {
        let view = VideoSurfaceView()
        connection.video = view
        view.onTouch = { [weak connection] phase, point in
            connection?.send(.touch(phase, x: Double(point.x), y: Double(point.y)))
        }
        view.onText = { [weak connection] in connection?.send(.text($0)) }
        view.onKey = { [weak connection] in connection?.send(.key($0)) }
        view.onNeedsKeyFrame = { [weak connection] in connection?.requestKeyFrame() }
        let size = $videoSize, keyboard = $keyboard
        view.onVideoSize = { size.wrappedValue = $0 }
        view.onKeyboardDismissed = { keyboard.wrappedValue = false }
        return view
    }

    func updateUIView(_ view: VideoSurfaceView, context: Context) {
        if connection.video !== view { connection.video = view }
        view.wantsKeyboard = keyboard
    }

    static func dismantleUIView(_ view: VideoSurfaceView, coordinator: ()) {
        view.wantsKeyboard = false
    }
}
