import AVFoundation
import AVKit
import Combine
import UIKit

/// Floats the open device's live picture over other apps, from its button or when PhoneUse
/// goes to the background. The Mac keeps streaming; pausing in the window freezes the picture.
@MainActor
final class PictureInPicture: NSObject, ObservableObject {
    static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    @Published private(set) var isPossible = false
    @Published private(set) var isActive = false
    /// Changes when the picture's layer is left in a closed window and the view must make a new one.
    @Published private(set) var surface = 0

    /// Content meant to be the user's focus: start when the app leaves the foreground.
    var startsAutomatically = false {
        didSet { controller?.canStartPictureInPictureAutomaticallyFromInline = startsAutomatically }
    }
    var onFailure: ((Error) -> Void)?

    private var controller: AVPictureInPictureController?
    private weak var layer: AVSampleBufferDisplayLayer?
    private var possibleObservation: NSKeyValueObservation?
    private var endObservation: AnyCancellable?
    private let playback = LivePlayback()

    /// Closes the window whenever `ended` turns true, such as when the stream stops for good.
    /// SwiftUI holds view updates while the app is in the background, which is where the
    /// window shows, so this watches the source instead of a view's `onChange`.
    func stop(when ended: some Publisher<Bool, Never>) {
        endObservation = ended.removeDuplicates().filter { $0 }.sink { [weak self] _ in
            Self.onMain { self?.stop() }
        }
    }

    /// `freeze` holds the current picture while the window is paused.
    func attach(_ layer: AVSampleBufferDisplayLayer, freeze: @escaping (Bool) -> Void) {
        guard Self.isSupported, layer !== self.layer else { return }
        detach()
        // Picture in Picture needs a playback session, shared with device sound.
        PlaybackAudioSession.acquire()

        playback.paused = false
        playback.freeze = freeze
        let controller = AVPictureInPictureController(
            contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: playback))
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = startsAutomatically
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
            let possible = controller.isPictureInPicturePossible
            Self.onMain { self?.isPossible = possible }
        }
        self.controller = controller
        self.layer = layer
    }

    /// Lets go of `layer`, unless a newer view already attached its own.
    func detach(_ layer: AVSampleBufferDisplayLayer) {
        if layer === self.layer { detach() }
    }

    private func detach() {
        guard let controller else { return }
        possibleObservation = nil
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
        controller.delegate = nil
        self.controller = nil
        layer = nil
        unfreeze()
        playback.freeze = nil
        isPossible = false
        isActive = false
        PlaybackAudioSession.release()
    }

    func start() {
        guard let controller, controller.isPictureInPicturePossible, !controller.isPictureInPictureActive else { return }
        controller.startPictureInPicture()
    }

    func stop() {
        guard let controller, controller.isPictureInPictureActive else { return }
        guard UIApplication.shared.applicationState == .background else {
            controller.stopPictureInPicture()
            return
        }
        // AVKit ignores a stop in the background, where it cannot restore into the app.
        // Dropping the content closes the window but keeps the layer in it, so start over
        // with a new view when the app returns.
        controller.contentSource = nil
        detach()
        surface += 1
    }

    func toggle() {
        if isActive { stop() } else { start() }
    }

    private func unfreeze() {
        guard playback.paused else { return }
        playback.paused = false
        playback.freeze?(false)
        controller?.invalidatePlaybackState()
    }

    private func ended() {
        isActive = false
        // Back inline, the picture is live again.
        unfreeze()
    }

    /// AVKit calls its delegates on the main thread; keep state changes there if one does not.
    fileprivate nonisolated static func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
    }
}

extension PictureInPicture: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Self.onMain { [weak self] in self?.isActive = true }
    }

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        // Uncover the inline picture before the window animates back into it.
        Self.onMain { [weak self] in self?.ended() }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Self.onMain { [weak self] in self?.ended() }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        Self.onMain { [weak self] in
            self?.ended()
            self?.onFailure?(error)
        }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        // The remote screen stays presented underneath the window.
        completionHandler(true)
    }
}

/// Live content: no timeline or skipping, and play/pause freezes the picture.
private final class LivePlayback: NSObject, AVPictureInPictureSampleBufferPlaybackDelegate, @unchecked Sendable {
    /// Main thread only, like AVKit's calls.
    var paused = false
    var freeze: ((Bool) -> Void)?

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        PictureInPicture.onMain { [self] in
            guard paused == playing else { return }
            paused = !playing
            freeze?(!playing)
            controller.invalidatePlaybackState()
        }
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        paused
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
