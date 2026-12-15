import AVFoundation

/// The one playback audio session behind Picture in Picture and device sound. It stays active
/// while anything holds it and deactivates, letting other apps' audio resume, after the last
/// holder lets go. Every acquire must be balanced by exactly one release.
@MainActor
enum PlaybackAudioSession {
    private static var holders = 0

    static func acquire() {
        let session = AVAudioSession.sharedInstance()
        // Set the category on every acquire, even while active: Picture in Picture reads it when
        // its controller is created. Mixing keeps a silent stream from interrupting other audio.
        try? session.setCategory(.playback, mode: .moviePlayback, options: .mixWithOthers)
        try? session.setActive(true)
        holders += 1
    }

    static func release() {
        guard holders > 0 else { return }
        holders -= 1
        if holders == 0 {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
