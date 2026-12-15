import AVFoundation
import AVKit
import UIKit
import MediaPlayer

final class ReadyItem: AVPlayerItem {
    var simulatedStatus: AVPlayerItem.Status = .readyToPlay {
        willSet { willChangeValue(forKey: "status") }
        didSet { didChangeValue(forKey: "status") }
    }
    override var status: AVPlayerItem.Status { simulatedStatus }
}

// Record every positive rate request, even if another command immediately pauses.
final class PlayerSpy: AVPlayer {
    var item: ReadyItem? = ReadyItem(asset: AVMutableComposition()) {
        willSet { willChangeValue(forKey: "currentItem") }
        didSet { didChangeValue(forKey: "currentItem") }
    }
    override var currentItem: AVPlayerItem? { item }
    var starts: [Float] = []
    private var speed: Float = 1
    var buffering = false
    @objc dynamic override var timeControlStatus: AVPlayer.TimeControlStatus {
        if speed == 0 { return .paused }
        return buffering ? .waitingToPlayAtSpecifiedRate : .playing
    }
    var finishSeek: ((Bool) -> Void)?
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
                       completionHandler: @escaping @Sendable (Bool) -> Void) {
        finishSeek = completionHandler
    }

    override func replaceCurrentItem(with newItem: AVPlayerItem?) {
        if let newItem = newItem as? ReadyItem { item = newItem }
    }

    @objc dynamic override var rate: Float {
        get { speed }
        set {
            willChangeValue(forKey: "rate")
            willChangeValue(forKey: "timeControlStatus")
            speed = newValue
            didChangeValue(forKey: "timeControlStatus")
            didChangeValue(forKey: "rate")
            if speed > 0 { starts.append(speed) }
        }
    }
    override func play() { rate = 1 }
    override func playImmediately(atRate speed: Float) { rate = speed }
    override func pause() { rate = 0 }
}

final class TestVideoManager: RCTVideoManager {
    weak var video: TestVideo?

    override func performOnVideoView(withReactTag reactTag: NSNumber, callback: @escaping (RCTVideo?) -> Void) {
        callback(video)
    }
}

final class TestVideo: RCTVideo {
    // Route both PiP exit callbacks through the real foreground handlers.
    var pipExit: ((TestVideo) -> Void)?
    var userClosedPiP = false

    override var isPictureInPictureUserExit: Bool { userClosedPiP }
    override func isPictureInPictureActive() -> Bool { pipExit != nil || super.isPictureInPictureActive() }

    override func exitPictureInPicture() {
        let callback = pipExit
        pipExit = nil
        callback?(self)
    }

    func foreground() {
        applicationWillEnterForeground(notification: nil)
        applicationDidBecomeActive(notification: nil)
        drainMainQueue()
    }

    var spy: PlayerSpy { _player as! PlayerSpy }

    func bridgePause(_ paused: Bool) {
        let manager = TestVideoManager()
        manager.video = self
        manager.setPlayerPauseStateCmd(0, paused: paused)
    }

    var preparedItem: AVPlayerItem?
    override func preparePlayerItem() async throws -> AVPlayerItem {
        return preparedItem ?? ReadyItem(asset: AVMutableComposition())
    }

    func finishQueueLoad() {
        precondition(isSetSourceOngoing)
        let deadline = Date(timeIntervalSinceNow: 2)
        while isSetSourceOngoing && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(!isSetSourceOngoing)
    }

    var useRealSession = false
    var canActivate = true
    var activationAttempts = 0

    override func reactivateAudioSession() -> Bool {
        activationAttempts += 1
        return canActivate && (!useRealSession || super.reactivateAudioSession())
    }

    func reachEnd(of item: AVPlayerItem? = nil) {
        handlePlayerItemDidReachEnd(notification: NSNotification(
            name: .AVPlayerItemDidPlayToEndTime, object: item ?? spy.currentItem
        ))
    }

    func systemPause(rawReason: Bool = false) {
        let player = _player!
        player.pause()
        let reason = AVPlayer.RateDidChangeReason.audioSessionInterrupted
        let value: Any = rawReason ? reason.rawValue as Any : reason
        NotificationCenter.default.post(
            name: AVPlayer.rateDidChangeNotification, object: player,
            userInfo: [AVPlayer.rateDidChangeReasonKey: value]
        )
    }

    func interrupt(_ type: AVAudioSession.InterruptionType, options: AVAudioSession.InterruptionOptions? = nil) {
        var info = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        info[AVAudioSessionInterruptionOptionKey] = options?.rawValue
        audioSessionInterruption(notification: NSNotification(
            name: AVAudioSession.interruptionNotification, object: nil, userInfo: info
        ))
    }
}

func drainMainQueue() {
    var restored = false
    DispatchQueue.main.async { restored = true }
    let deadline = Date(timeIntervalSinceNow: 2)
    while !restored && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    precondition(restored)
}

var failures = 0
func check(_ name: String, expected: [Float] = [], expectedPlayingEvents: Int? = nil,
           expectedEvents: [Bool]? = nil, buffering: Bool = false, initiallyStopped: Bool = false,
           _ actions: (TestVideo) -> Void) {
    let view = TestVideo(eventDispatcher: nil)
    // A later global interruption must only reach the current fixture.
    defer {
        view.removeFromSuperview()
        fflush(stdout)
    }
    view.setDisableAudioSessionManagement(true)
    let player = PlayerSpy()
    if initiallyStopped { player.pause() }
    player.buffering = buffering
    view._player = player
    var events: [Bool] = []
    view.onVideoPlaybackStateChanged = { event in
        if let playing = event?["isPlaying"] as? Bool { events.append(playing) }
    }
    let observation = player.observe(\.timeControlStatus, options: [.initial, .old],
                                     changeHandler: view.handleTimeControlStatusChange)
    defer { observation.invalidate() }
    // Discard only the already-playing fixture's initial event. An initial
    // .paused or .waiting observation must not signal a playback stop.
    if !initiallyStopped && !buffering && events == [true] { events.removeAll() }
    actions(view)
    let eventsMatch = expectedEvents.map { events == $0 }
        ?? (events.filter { $0 }.count == (expectedPlayingEvents ?? expected.count))
    if player.starts == expected && eventsMatch {
        print("PASS", name)
    } else {
        print("FAIL", name, "play requests:", player.starts, "events:", events)
        failures += 1
    }
}

func withCarPlay(_ actions: () -> Void) {
    let original = NowPlayingInfoCenterManager.carPlayHandlesResume
    NowPlayingInfoCenterManager.carPlayHandlesResume = { true }
    defer { NowPlayingInfoCenterManager.carPlayHandlesResume = original }
    actions()
}

check("CarPlay owns Play and Toggle but direct Pause still stops playback", expectedEvents: [false]) { view in
    let center = NowPlayingInfoCenterManager.shared
    center.registerPlayer(player: view.spy, videoView: view)
    defer { center.removePlayer(player: view.spy) }
    withCarPlay {
        precondition(center.handleRemotePause() == .success && view.spy.rate == 1)
        precondition(center.handleRemotePause(true) == .success && view.spy.rate == 0)
        precondition(center.handleRemotePause(false) == .success)
        precondition(center.handleRemotePause() == .success)
    }
}
check("CarPlay disconnect before end still requires authorized Play", expected: [1.75],
      expectedEvents: [true]) { view in
    withCarPlay { view.interrupt(.began) }
    precondition(view.spy.rate == 0)
    view.setRate(1.75)
    view.interrupt(.ended, options: .shouldResume)
    view.foreground()
    precondition(view.activationAttempts == 0 && view.spy.starts.isEmpty)
    view.bridgePause(false)
    precondition(view.activationAttempts == 1)
}
check("CarPlay connects during interruption", expectedEvents: [false]) { view in
    view.systemPause()
    view.interrupt(.began)
    withCarPlay { view.interrupt(.ended, options: .shouldResume) }
    view.foreground()
    precondition(view.activationAttempts == 0)
}

check("end without begin") { view in
    view.interrupt(.ended, options: .shouldResume)
}
check("missing option") { view in
    view.interrupt(.began)
    view.interrupt(.ended)
}
check("resume denied, then stale end") { view in
    view.interrupt(.began)
    view.interrupt(.ended, options: [])
    view.interrupt(.ended, options: .shouldResume)
}
check("repeated false props after denied end stay stopped", expectedEvents: [false]) { view in
    view.interrupt(.began)
    view.interrupt(.ended, options: [])
    view.setPaused(false)
    view.foreground()
    view.setPaused(false)
    precondition(view.activationAttempts == 0)
}
for missingEnd in [false, true] {
    check("declarative Play after interrupted playback, missingEnd=\(missingEnd)",
          expected: [1.75], expectedEvents: [false, true]) { view in
        view.interrupt(.began)
        if !missingEnd { view.interrupt(.ended, options: []) }
        view.setRate(1.75)
        view.setPaused(true)
        view.foreground()
        precondition(view.activationAttempts == 0 && view.spy.starts.isEmpty)
        view.setPaused(false)
        view.interrupt(.ended, options: .shouldResume)
        precondition(view.activationAttempts == 1)
    }
}
check("declarative Pause cancels auto-resume then Play recovers", expected: [1.5],
      expectedEvents: [false, true]) { view in
    view.interrupt(.began)
    view.setPaused(true)
    view.interrupt(.ended, options: .shouldResume)
    view.setRate(1.5)
    precondition(view.activationAttempts == 0 && view.spy.rate == 0)
    view.setPaused(false)
}
check("declarative Play attempts activation before recovery without an end", expected: [0.75],
      expectedEvents: [false, false, true]) { view in
    view.setPaused(true)
    view.interrupt(.began)
    view.canActivate = false
    view.setPaused(false)
    view.foreground()
    precondition(view.spy.rate == 0 && view.activationAttempts == 1)
    view.canActivate = true
    view.setRate(0.75)
    view.setPaused(false)
    view.foreground()
    precondition(view.spy.rate == 0 && view.activationAttempts == 1)
    view.setPaused(true)
    view.setPaused(false)
    precondition(view.activationAttempts == 2)
}
check("imperative Pause cannot arm a false prop refresh", expectedEvents: [false]) { view in
    view.interrupt(.began)
    view.bridgePause(true)
    view.interrupt(.ended, options: .shouldResume)
    view.setPaused(false)
    view.foreground()
    precondition(view.activationAttempts == 0)
}
check("paused before interruption") { view in
    view.setPaused(true)
    view.interrupt(.began)
    view.interrupt(.ended, options: .shouldResume)
}
for preloaded in [false, true] {
    for allowed in [false, true] {
        check("prop Play after interruption of paused item, preloaded=\(preloaded), allowed=\(allowed)",
              expected: [1.75], expectedEvents: preloaded ? [true] : [false, true],
              initiallyStopped: preloaded) { view in
            view.setPaused(true)
            view.setRate(1.75)
            view.interrupt(.began)
            view.interrupt(.ended, options: allowed ? .shouldResume : [])
            view.foreground()
            precondition(view.spy.rate == 0)
            view.setPaused(false)
        }
    }
}
check("a second interruption cannot undo a denied resume", expectedEvents: [false]) { view in
    view.interrupt(.began)
    view.interrupt(.ended, options: [])
    view.interrupt(.began)
    view.interrupt(.ended, options: .shouldResume)
    view.setPaused(false)
    view.foreground()
}
check("system paused before interruption notification", expected: [1]) { view in
    view.systemPause()
    view.interrupt(.began)
    view.interrupt(.ended, options: .shouldResume)
}
check("rate change reason arrives after interruption notification", expected: [1]) { view in
    view._player?.pause()
    view.interrupt(.began)
    view.systemPause(rawReason: true)
    view.interrupt(.ended, options: .shouldResume)
}
for buffering in [false, true] {
    check("late rate reason after denied end cannot prime another interruption, buffering=\(buffering)",
          expectedEvents: [false], buffering: buffering) { view in
        view.interrupt(.began)
        view.interrupt(.ended, options: [])
        view.systemPause()
        view.interrupt(.began)
        view.spy.buffering = false
        view.interrupt(.ended, options: .shouldResume)
    }
    check("player-first stop, then begin, then reason, buffering=\(buffering)",
          expected: [1], expectedEvents: [false, true], buffering: buffering) { view in
        view.spy.pause()
        view.interrupt(.began)
        view.systemPause(rawReason: true)
        view.spy.buffering = false
        view.interrupt(.ended, options: .shouldResume)
    }
}
check("rate reason without a playback attempt is ignored", expectedEvents: [], initiallyStopped: true) { view in
    view.systemPause()
    view.interrupt(.began)
    view.interrupt(.ended, options: .shouldResume)
}
check("late rate change cannot undo explicit pause") { view in
    view.interrupt(.began)
    view.setPaused(true)
    view.systemPause()
    view.interrupt(.ended, options: .shouldResume)
}
check("system pause with denied end stays paused") { view in
    view.systemPause()
    view.interrupt(.began)
    view.interrupt(.ended, options: [])
    view.applyModifiers()
    precondition(view.activationAttempts == 0)
}
check("unrelated stop before interruption") { view in
    view._player?.pause()
    view.interrupt(.began)
    view.interrupt(.ended, options: .shouldResume)
    view.applyModifiers()
}
check("explicit pause during interruption") { view in
    view.interrupt(.began)
    view.setPaused(true)
    view.interrupt(.ended, options: .shouldResume)
}
check("pending rate correction cannot restart interrupted playback") { view in
    view.setRate(1.5)
    view.setPaused(false)
    (view._player as? PlayerSpy)?.starts.removeAll()
    view.interrupt(.began)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
    view.interrupt(.ended, options: [])
}
check("ignored play request cannot bypass a denied resume") { view in
    view.interrupt(.began)
    view.setPaused(false)
    view.interrupt(.ended, options: [])
    view.applyModifiers()
}
check("item replaced during interruption") { view in
    view.interrupt(.began)
    (view._player as? PlayerSpy)?.item = ReadyItem(asset: AVMutableComposition())
    view.interrupt(.ended, options: .shouldResume)
}
check("UI refresh preserves resume", expected: [1]) { view in
    view.interrupt(.began)
    view.applyModifiers()
    view.interrupt(.ended, options: .shouldResume)
}
check("resume once at current speed", expected: [1.5]) { view in
    view.interrupt(.began)
    view.interrupt(.began)
    view.setRate(1.5)
    view.interrupt(.ended, options: .shouldResume)
    view.interrupt(.ended, options: .shouldResume)
}
check("foreground and prop refresh alone do not restart playback") { view in
    view.interrupt(.began)
    view.applicationWillEnterForeground(notification: nil)
    view.applicationDidBecomeActive(notification: nil)
    view.setPaused(false)
    precondition(view.activationAttempts == 0)
}
check("Play recovers without end and a late end cannot override Pause", expected: [1.5]) { view in
    view.interrupt(.began)
    view.applicationWillEnterForeground(notification: nil)
    view.setRate(1.5)
    precondition(view.requestPause(false))
    precondition(view.activationAttempts == 1)
    view.setPaused(true)
    view.interrupt(.ended, options: .shouldResume)
    view.applyModifiers()
}
check("activation failure keeps Play retryable", expected: [1]) { view in
    view.interrupt(.began)
    view.canActivate = false
    precondition(!view.requestPause(false))
    view.setPaused(false)
    view.applyModifiers()
    precondition(view._player?.rate == 0)
    view.canActivate = true
    precondition(view.requestPause(false))
    precondition(view.activationAttempts == 2)
}
check("automatic activation failure stays paused") { view in
    view.interrupt(.began)
    view.canActivate = false
    view.interrupt(.ended, options: .shouldResume)
    view.interrupt(.ended, options: .shouldResume)
    view.applyModifiers()
    precondition(view.activationAttempts == 1)
}
check("Play after delayed begin on foreground", expected: [1]) { view in
    view.applicationWillEnterForeground(notification: nil)
    (view._player as? PlayerSpy)?.starts.removeAll()
    view.systemPause()
    view.interrupt(.began)
    precondition(view.requestPause(false))
    view.interrupt(.ended, options: .shouldResume)
    precondition(view.activationAttempts == 1)
}
check("manual pause survives foreground, explicit Play still works", expected: [1]) { view in
    view.setPaused(true)
    view.interrupt(.began)
    view.applicationWillEnterForeground(notification: nil)
    precondition(view._player?.rate == 0)
    precondition(view.requestPause(false))
}
check("ordinary foreground respects Pause") { view in
    view.setPlayInBackground(true)
    view.setPaused(true)
    view.foreground()
}
let pipCallbacks: [(String, (TestVideo) -> Void)] = [
    ("PiP controller", { $0._onPictureInPictureExit() }),
    ("player view controller", { $0.handlePictureInPictureExit() }),
]
for (name, callback) in pipCallbacks {
    check("\(name) foreground respects Pause at 1x") { view in
        view.setPlayInBackground(true)
        view.pipExit = callback
        view.setPaused(true)
        view.foreground()
    }
    check("\(name) foreground respects PiP control Pause at 1.5x") { view in
        view.setPlayInBackground(true)
        view.pipExit = callback
        view._player?.pause()
        view.setRate(1.5)
        view.foreground()
    }
    check("\(name) foreground during interruption waits for permission") { view in
        view.setPlayInBackground(true)
        view.pipExit = callback
        view.interrupt(.began)
        view.foreground()
        precondition(view.activationAttempts == 0)
    }
    check("\(name) deferred active exit respects intervening Pause") { view in
        callback(view)
        view.setPaused(true)
        drainMainQueue()
    }
    check("\(name) background exit preserves playing speed") { view in
        view.setPlayInBackground(true)
        view.setRate(1.5)
        (view._player as? PlayerSpy)?.starts.removeAll()
        callback(view)
        precondition(view._player?.rate == 1.5)
    }
    for interrupted in [false, true] {
        check("\(name) close cancels synchronously, interrupted=\(interrupted)",
              expectedEvents: [false]) { view in
            view.setPlayInBackground(true)
            view.userClosedPiP = true
            if interrupted { view.interrupt(.began) }
            callback(view)
            precondition(view.spy.rate == 0)
            if interrupted { view.interrupt(.ended, options: .shouldResume) }
            drainMainQueue()
            precondition(view.spy.rate == 0 && view.activationAttempts == 0)
        }
    }
}

for speed: Float in [1, 1.5] {
    check("Pause before seek completion at \(speed)x") { view in
        view.setRate(speed)
        view.spy.starts.removeAll()
        view.setSeek(4, 0)
        view.setPaused(true)
        view.spy.finishSeek!(true)
    }
}
check("Pause after seek completion blocks delayed speed correction") { view in
    view.setRate(1.5)
    view.spy.starts.removeAll()
    view.setSeek(4, 0)
    view.spy.finishSeek!(true)
    view.setPaused(true)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
}
check("successful seek corrects speed only while playing", expected: [1.5], expectedPlayingEvents: 0) { view in
    view.setRate(1.5)
    view.setSeek(4, 0)
    view.spy.rate = 1
    view.spy.starts.removeAll()
    view.spy.finishSeek!(true)
}
check("seek respects a newer speed selection") { view in
    view.setSeek(4, 0)
    view.setRate(1.75)
    view.spy.starts.removeAll()
    view.spy.finishSeek!(true)
    precondition(view.spy.rate == 1.75)
}
check("cancelled restoration seek releases loading without restoring speed") { view in
    view.setPaused(true)
    view.setRate(1.75)
    var completions = 0
    view.onVideoSeek = { _ in completions += 1 }
    view.setSeek(4, 0)
    view.spy.finishSeek!(false)
    precondition(completions == 1 && view.spy.rate == 0)
}
check("cancelled seek on a replaced item cannot release the new load") { view in
    view.onVideoSeek = { _ in preconditionFailure("stale seek reached JS") }
    view.setSeek(4, 0)
    view.spy.item = ReadyItem(asset: AVMutableComposition())
    view.spy.finishSeek!(false)
}
check("cancelled seek cannot restart after interruption") { view in
    view.setSeek(4, 0)
    view.interrupt(.began)
    view.spy.finishSeek!(false)
    view.interrupt(.ended, options: [])
}

let queue: NSArray = [["uri": "first"], ["uri": "second"]]
for previous in [false, true] {
    let direction = previous ? "Previous" : "Next"
    check("\(direction) cannot restart after Pause and queue clear") { view in
        view.setPlayInBackground(true)
        view.setQueue(queue)
        view.handleNextTrack()
        if previous {
            view.handleNextTrack()
            view.handlePreviousTrack()
        }
        view.setPaused(true)
        view.setQueue([])
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
    }
}
check("queue release and manual Pause survive the new item", expectedEvents: [false]) { view in
    view.setPlayInBackground(true)
    view.setQueue(queue)
    view.interrupt(.began)
    view.handleNextTrack()
    view.setQueue([])
    view.setPaused(true)
    view.interrupt(.ended, options: .shouldResume)
    view.finishQueueLoad()
    view.foreground()
}
check("queue replacement respects Pause during loading") { view in
    view.setPlayInBackground(true)
    view.setQueue(queue)
    view.handleNextTrack()
    view.setPaused(true)
    view.finishQueueLoad()
}
check("queue replacement continues at selected speed", expected: [1.5]) { view in
    view.setPlayInBackground(true)
    view.setRate(1.5)
    view.spy.starts.removeAll()
    view.setQueue(queue)
    view.handleNextTrack()
    view.finishQueueLoad()
}
check("restart first queue item while paused stays paused") { view in
    view.setQueue(queue)
    view.setPaused(true)
    view.handlePreviousTrack()
}

check("interruption while waiting without end", expectedEvents: [false], buffering: true) { view in
    view.interrupt(.began)
    view.foreground()
}
check("interruption while waiting with denied end", expectedEvents: [false], buffering: true) { view in
    view.interrupt(.began)
    view.interrupt(.ended, options: [])
}
check("Play after buffering Pause uses selected speed", expected: [1.5], expectedEvents: [false, true], buffering: true) { view in
    view.spy.pause()
    view.setRate(1.5)
    view.spy.buffering = false
    precondition(view.requestPause(false))
}
check("interrupted buffering resumes when permitted", expected: [1.5], expectedEvents: [false, true], buffering: true) { view in
    view.systemPause()
    view.interrupt(.began)
    view.setRate(1.5)
    view.spy.buffering = false
    view.interrupt(.ended, options: .shouldResume)
}
check("denied end cannot release a queue handoff") { view in
    view.setQueue(queue)
    view.interrupt(.began)
    view.handleNextTrack()
    view.interrupt(.ended, options: [])
    view.finishQueueLoad()
    view.foreground()
    view.setPaused(false)
}
check("denied resume does not strand a new source", expected: [1.75]) { view in
    view.interrupt(.began)
    view.interrupt(.ended, options: [])
    view.setRate(1.75)
    view.setSrc(["uri": "replacement"])
    view.finishQueueLoad()
}
check("old end cannot release an unrelated replacement", expected: [1.75]) { view in
    view.interrupt(.began)
    view.setRate(1.75)
    view.setSrc(["uri": "unrelated"])
    view.finishQueueLoad()
    view.interrupt(.ended, options: .shouldResume)
    view.foreground()
    precondition(view.spy.starts.isEmpty)
    view.bridgePause(false)
}
check("natural end cancels pending resume") { view in
    view.interrupt(.began)
    view.reachEnd()
    view.interrupt(.ended, options: .shouldResume)
    precondition(view.activationAttempts == 0)
}
check("Pause while waiting prevents deferred fullscreen Play", expectedEvents: [false], buffering: true) { view in
    let item = view.spy.currentItem!
    view.bridgePause(true)
    view.resumeAfterFullscreenExit(item: item)
    view.foreground()
}
check("remote Pause during queue loading survives readiness") { view in
    let center = NowPlayingInfoCenterManager.shared
    view.setShowNotificationControls(true)
    center.registerPlayer(player: view.spy, videoView: view)
    defer { center.removePlayer(player: view.spy) }
    view.setQueue(queue)
    view.handleNextTrack()
    precondition(center.handleRemotePause(true) == .success)
    view.finishQueueLoad()
    view.foreground()
}

for missingEnd in [false, true] {
    check("AVKit Play retries activation, missingEnd=\(missingEnd)", expected: [1],
          expectedEvents: [false, false, true]) { view in
        view.interrupt(.began)
        if !missingEnd { view.interrupt(.ended, options: []) }
        view.canActivate = false
        view.spy.play()
        precondition(view.spy.rate == 0 && view.activationAttempts == 1)
        view.canActivate = true
        view.spy.play()
        precondition(view.spy.rate == 1 && view.activationAttempts == 2)
        view.interrupt(.ended, options: .shouldResume)
    }
}
for sameTurn in [true, false] {
    check("batched Pause and Play respect a subsequent Pause, sameTurn=\(sameTurn)",
          expected: [1], expectedEvents: [false, true, false]) { view in
        view.bridgePause(true)
        view.bridgePause(false)
        // React batches both commands and never sends either mirror.
        if !sameTurn { drainMainQueue() }
        view.setPaused(true)
        drainMainQueue()
        precondition(view.spy.rate == 0)
    }
}
check("late Play render cannot undo a newer imperative Pause", expected: [1.75]) { view in
    view.setPaused(true)
    view.setRate(1.75)
    view.bridgePause(false)
    view.bridgePause(true)
    view.setPaused(false)
    precondition(view.spy.rate == 0)
    view.setPaused(true)
    view.foreground()
}
check("late Pause render cannot undo a newer imperative Play", expected: [1.75]) { view in
    view.setRate(1.75)
    view.spy.starts.removeAll()
    view.bridgePause(true)
    view.bridgePause(false)
    view.setPaused(true)
    precondition(view.spy.rate == 1.75)
    view.interrupt(.began)
    view.setPaused(false)
    precondition(view.activationAttempts == 0 && view.spy.rate == 0)
}
check("delayed Play prop after interruption does not retry", expected: [1.75]) { view in
    view.setPaused(true)
    view.setRate(1.75)
    view.bridgePause(false)
    view.interrupt(.began)
    view.setPaused(false)
    view.foreground()
    precondition(view.activationAttempts == 0 && view.spy.rate == 0)
}
check("bridge retry after failed activation and delayed mirror", expected: [1.75],
      expectedEvents: [false, false, true]) { view in
    view.setPaused(true)
    view.interrupt(.began)
    view.setRate(1.75)
    view.canActivate = false
    view.bridgePause(false)
    view.setPaused(false)
    view.foreground()
    precondition(view.activationAttempts == 1 && view.spy.rate == 0)
    view.canActivate = true
    view.bridgePause(false)
    view.interrupt(.ended, options: .shouldResume)
    precondition(view.activationAttempts == 2)
}
check("remote Pause at zero cancels resume and delayed Play mirror", expected: [1.75, 1.75, 1.75]) { view in
    let center = NowPlayingInfoCenterManager.shared
    center.registerPlayer(player: view.spy, videoView: view)
    defer { center.removePlayer(player: view.spy) }
    view.setPaused(true)
    view.setRate(1.75)
    view.bridgePause(false)
    view.interrupt(.began)
    precondition(center.handleRemotePause(true) == .success)
    view.setPaused(false)
    view.interrupt(.ended, options: .shouldResume)
    view.foreground()
    precondition(view.spy.rate == 0 && view.activationAttempts == 0)
    view.canActivate = false
    precondition(center.handleRemotePause(false) == .commandFailed && view.spy.rate == 0)
    view.canActivate = true
    precondition(center.handleRemotePause() == .success && view.spy.rate == 1.75)
    view.bridgePause(true)
    precondition(center.handleRemotePause(false) == .success)
    view.setPaused(true)
    precondition(view.spy.rate == 1.75)
}
for pause in [true, false] {
    check("foreground after lifecycle pause, manual Pause=\(pause)", expected: pause ? [] : [1.75]) { view in
        view.setRate(1.75)
        view.spy.starts.removeAll()
        view.applicationWillResignActive(notification: nil)
        view.applicationDidEnterBackground(notification: nil)
        if pause { view.bridgePause(true) }
        view.foreground()
    }
    check("initial waiting, Pause=\(pause)", expected: pause ? [] : [1.75], initiallyStopped: true) { view in
        let item = ReadyItem(asset: AVMutableComposition())
        item.simulatedStatus = .unknown
        view.preparedItem = item
        view.setRate(1.75)
        view.setSrc(["uri": "first"])
        view.finishQueueLoad()
        view.interrupt(.began)
        if pause { view.bridgePause(true) }
        view.interrupt(.ended, options: .shouldResume)
        precondition(view.spy.starts.isEmpty)
        item.simulatedStatus = .readyToPlay
        drainMainQueue()
        view.foreground()
    }
}
for previous in [false, true] {
    for endFirst in [false, true] {
        check("queue clear during handoff previous=\(previous) endFirst=\(endFirst)",
              expected: [1.75], expectedPlayingEvents: previous ? 3 : 1) { view in
            view.setPlayInBackground(true)
            view.setQueue(queue)
            if previous {
                for _ in 0..<2 {
                    view.handleNextTrack()
                    view.finishQueueLoad()
                }
            }
            let old = view.spy.currentItem
            view.spy.starts.removeAll()
            view.interrupt(.began)
            view.setRate(1.75)
            if previous { view.handlePreviousTrack() } else { view.handleNextTrack() }
            view.setQueue([])
            if endFirst { view.interrupt(.ended, options: .shouldResume) }
            precondition(view.spy.starts.isEmpty)
            view.finishQueueLoad()
            precondition(view.spy.currentItem !== old)
            view.reachEnd(of: old)
            if !endFirst {
                precondition(view.spy.starts.isEmpty)
                view.interrupt(.ended, options: .shouldResume)
            }
            view.foreground()
            precondition(view.spy.rate == 1.75)
        }
    }
}

func broadcastInterruption(_ type: AVAudioSession.InterruptionType, options: AVAudioSession.InterruptionOptions? = nil) {
    var info = [AVAudioSessionInterruptionTypeKey: type.rawValue]
    info[AVAudioSessionInterruptionOptionKey] = options?.rawValue
    NotificationCenter.default.post(name: AVAudioSession.interruptionNotification,
                                    object: AVAudioSession.sharedInstance(), userInfo: info)
}

for missingEnd in [false, true] {
    check("remote controls cannot reactivate on foreground, missingEnd=\(missingEnd)",
          expected: [1.75], expectedEvents: [false, true]) { view in
        let manager = AudioSessionManager.shared
        view.setDisableAudioSessionManagement(false)
        view.useRealSession = true
        view.setPlayInBackground(true)
        view._showNotificationControls = true
        manager.setRemoteControlEventsActive(true)
        defer { manager.setRemoteControlEventsActive(false) }
        precondition(manager.isAudioSessionActive)
        broadcastInterruption(.began)
        if !missingEnd { broadcastInterruption(.ended, options: []) }
        view.foreground()
        manager.setRemoteControlEventsActive(true)
        precondition(!manager.isAudioSessionActive && view.spy.rate == 0)
        view.setRate(1.75)
        precondition(view.requestPause(false) && manager.isAudioSessionActive)
    }
}

// Exercise actual transport and session activation with generated silent audio.
// Only the interruption notifications are simulated.
func checkRealPlayer() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160000)!
    silence.frameLength = silence.frameCapacity
    silence.floatChannelData![0].initialize(repeating: 0, count: Int(silence.frameLength))
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: silence)

    let view = TestVideo(eventDispatcher: nil)
    view.useRealSession = true
    defer { view.removeFromSuperview() }
    view.setPlayInBackground(true)
    view.setPlayWhenInactive(true)
    view.setRate(1.75)
    let item = AVPlayerItem(url: url)
    view.preparedItem = item
    view.setSrc(["uri": url.absoluteString])
    let deadline = Date(timeIntervalSinceNow: 10)
    while item.status != .readyToPlay && Date() < deadline { drainMainQueue() }
    precondition(item.status == .readyToPlay)
    let player = view._player!
    func confirmPlaying() {
        let start = player.currentTime().seconds
        let limit = Date(timeIntervalSinceNow: 5)
        while player.currentTime().seconds < start + 0.15 && Date() < limit { drainMainQueue() }
        precondition(player.timeControlStatus == .playing && player.rate == 1.75 && player.currentTime().seconds > start)
    }
    confirmPlaying()
    broadcastInterruption(.began)
    view.applicationWillEnterForeground(notification: nil)
    view.applicationDidBecomeActive(notification: nil)
    precondition(player.rate == 0)
    broadcastInterruption(.ended, options: .shouldResume)
    confirmPlaying()
    broadcastInterruption(.began)
    view.setPausedFromCommand(false)
    confirmPlaying()
    broadcastInterruption(.began)
    broadcastInterruption(.ended, options: [])
    let attempts = view.activationAttempts
    player.play() // AVKit uses the player directly, initially at 1x.
    confirmPlaying()
    precondition(view.activationAttempts == attempts + 1)
    view.setSeek(2, 0)
    view.setPausedFromCommand(true)
    broadcastInterruption(.ended, options: .shouldResume)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
    let stopped = player.currentTime().seconds
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
    precondition(player.rate == 0 && player.currentTime().seconds == stopped)
    print("PASS real AVPlayer 1.75x continuation, recovery and Pause")
}

try checkRealPlayer()

exit(failures == 0 ? 0 : 1)
