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
    var finishRepeat: ((Bool) -> Void)?
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
                       completionHandler: (@Sendable (Bool) -> Void)?) {
        finishRepeat = completionHandler
    }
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
    var transientPauseRate: Float?
    private var transientPause = false
    @objc dynamic override var timeControlStatus: AVPlayer.TimeControlStatus {
        if speed == 0 || transientPause { return .paused }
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
    func pauseBeforeRateSettles() {
        willChangeValue(forKey: "timeControlStatus")
        transientPause = true
        didChangeValue(forKey: "timeControlStatus")
        speed = 0
        transientPause = false
    }

    override func playImmediately(atRate rate: Float) {
        guard let transientPauseRate else {
            self.rate = rate
            return
        }
        // AVPlayer can report waiting → paused → playing at either zero or positive rate.
        buffering = true
        self.rate = rate
        willChangeValue(forKey: "timeControlStatus")
        transientPause = true
        speed = transientPauseRate
        didChangeValue(forKey: "timeControlStatus")
        willChangeValue(forKey: "timeControlStatus")
        speed = rate
        transientPause = false
        buffering = false
        didChangeValue(forKey: "timeControlStatus")
    }
    override func pause() { rate = 0 }
}

final class TestVideoManager: RCTVideoManager {
    weak var video: TestVideo?

    override func performOnVideoView(withReactTag reactTag: NSNumber, callback: @escaping (RCTVideo?) -> Void) {
        callback(video)
    }
}

final class TestVideo: RCTVideo {
    // Simulate UIKit's state and PiP callback while exercising the real foreground handlers.
    var pipExit: ((TestVideo) -> Void)?
    var exitState: UIApplication.State = .background
    var userClosedPiP: Bool? = false

    override var pictureInPictureApplicationState: UIApplication.State { exitState }
    override var isLayerPictureInPictureUserExit: Bool { userClosedPiP ?? super.isLayerPictureInPictureUserExit }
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

    func bridgePause(_ paused: Bool, commandId: NSNumber? = nil) {
        let manager = TestVideoManager()
        manager.video = self
        if let commandId {
            manager.setPlaybackIntentCmd(0, paused: paused, commandId: commandId)
        } else {
            manager.setPlayerPauseStateCmd(0, paused: paused)
        }
    }

    func renderPause(_ paused: Bool, commandId: Int, isCommand: Bool = true, isRestoration: Bool = false) {
        setPlaybackIntent(["paused": paused, "commandId": commandId, "isCommand": isCommand, "isRestoration": isRestoration])
    }

    // Most cases control installation separately. The remote-command tests
    // exercise the actual source initialization and control just item preparation.
    var duringSourcePreparation: (() -> Void)?
    var preparedItem: ReadyItem?
    var modifierApplications = 0
    override func applyModifiers() {
        super.applyModifiers()
        modifierApplications += 1
    }
    override func setSrc(_ source: NSDictionary!) {
        if duringSourcePreparation != nil { super.setSrc(source) }
        else { isSetSourceOngoing = true }
    }

    override func preparePlayerItem() async throws -> AVPlayerItem {
        await MainActor.run { duringSourcePreparation?() }
        return preparedItem ?? ReadyItem(asset: AVMutableComposition())
    }

    var onContentCompleteForAds: (() -> Void)?
    override var notifyAdLoaderOfContentEnd: (() -> Void)? { onContentCompleteForAds }
    var adIsPlaying = false
    var adPauseRequests: [Bool] = []
    override var isAdPlaybackActive: Bool { adIsPlaying }
    override func setAdPlaybackPaused(_ paused: Bool) {
        adPauseRequests.append(paused)
        adIsPlaying = !paused
    }

    func finishQueueLoad() {
        precondition(isSetSourceOngoing)
        let replacement = ReadyItem(asset: AVMutableComposition())
        Task { @MainActor in try await self.setupPlayer(playerItem: replacement) }
        let deadline = Date(timeIntervalSinceNow: 2)
        while isSetSourceOngoing && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(spy.currentItem === replacement)
    }

    var legacyRateNotifications = false
    override var reportsInterruptionRateReason: Bool { !legacyRateNotifications }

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
           expectedAdRequests: [Bool]? = nil, _ actions: (TestVideo) -> Void) {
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
    let adRequestsMatch = expectedAdRequests.map { view.adPauseRequests == $0 } ?? true
    if player.starts == expected && eventsMatch && adRequestsMatch {
        print("PASS", name)
    } else {
        print("FAIL", name, "play requests:", player.starts, "events:", events, "ad pauses:", view.adPauseRequests)
        failures += 1
    }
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
for cancel in [false, true] {
    check("Play retries activation after \(cancel ? "cancelled" : "denied") resume",
          expected: [1.5], expectedEvents: [false, false, true]) { view in
        view.interrupt(.began)
        if cancel { view.setPaused(true) }
        view.interrupt(.ended, options: cancel ? .shouldResume : [])
        view.foreground()
        view.setRate(1.5)
        precondition(view.activationAttempts == 0)
        view.canActivate = false
        view.bridgePause(false, commandId: 1)
        view.renderPause(false, commandId: 1)
        view.foreground()
        precondition(view.spy.rate == 0 && view.activationAttempts == 1)
        view.canActivate = true
        precondition(view.resumeFromCommand())
        precondition(view.activationAttempts == 2)
    }
}
for missingPlayer in [false, true] {
    check("idle view can start after interruption, missingPlayer=\(missingPlayer)",
          expected: [1], expectedEvents: [true], initiallyStopped: true) { view in
        let player = view.spy
        player.item = nil
        if missingPlayer { view._player = nil }
        view.interrupt(.began)
        view.interrupt(.ended, options: [])
        view._player = player
        player.item = ReadyItem(asset: AVMutableComposition())
        view.applyModifiers()
    }
}
check("a new source can start after denied resume", expected: [1], expectedEvents: [false, true]) { view in
    view.interrupt(.began)
    view.interrupt(.ended, options: [])
    view.setSrc(["uri": "replacement"])
    view.finishQueueLoad()
    view.setPaused(false)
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
    view.pauseFromCommand()
    view.interrupt(.ended, options: .shouldResume)
    view.setPaused(false)
    view.foreground()
    precondition(view.activationAttempts == 0)
}
check("new selection on the same item supersedes native Pause",
      expected: [1.75, 1.75], expectedEvents: [false, true, false, true]) { view in
    let manager = NowPlayingInfoCenterManager.shared
    manager.registerPlayer(player: view.spy, videoView: view)
    defer { manager.cleanup() }
    let item = view.spy.currentItem
    view.renderPause(false, commandId: 0, isCommand: false)
    view.setRate(1.75)
    view.spy.starts.removeAll()

    precondition(manager.pauseFromRemote() == .success)
    view.renderPause(false, commandId: 0, isCommand: false)
    view.renderPause(false, commandId: 1, isCommand: false, isRestoration: true)
    view.renderPause(false, commandId: 1, isCommand: false)
    if !view.spy.starts.isEmpty {
        print("FAIL passive policy restarted the first native Pause")
        failures += 1
    }

    view.renderPause(false, commandId: 2, isCommand: false)
    if view.spy.rate != 1.75 || view.spy.currentItem !== item || view.activationAttempts != 0 {
        print("FAIL fresh selection did not restart the existing item at 1.75x")
        failures += 1
    }
    view.renderPause(true, commandId: 2, isCommand: false)
    view.renderPause(true, commandId: 1, isCommand: false)
    view.bridgePause(true, commandId: 2)

    view.renderPause(true, commandId: 3, isCommand: false)
    view.renderPause(false, commandId: 3, isCommand: false)
    view.bridgePause(false, commandId: 3)
    if view.spy.rate != 0 {
        print("FAIL duplicate policy overrode the newer selection's Pause")
        failures += 1
    }
    view.renderPause(false, commandId: 4, isCommand: false)
}
for missingEnd in [false, true] {
    check("new selection can retry unavailable session on the same item, missing end=\(missingEnd)",
          expected: [1.75], expectedEvents: [false, false, true]) { view in
        view.renderPause(false, commandId: 0, isCommand: false)
        view.setRate(1.75)
        view.spy.starts.removeAll()
        view.interrupt(.began)
        if !missingEnd { view.interrupt(.ended, options: []) }

        view.canActivate = false
        view.renderPause(false, commandId: 1, isCommand: false)
        view.canActivate = true
        view.renderPause(false, commandId: 1, isCommand: false)
        view.renderPause(false, commandId: 2, isCommand: false, isRestoration: true)
        view.bridgePause(false, commandId: 2)
        view.foreground()
        if view.activationAttempts != 1 || view.spy.rate != 0 {
            print("FAIL fresh selection should try once and leave unavailable session stopped:", view.activationAttempts)
            failures += 1
        }

        view.renderPause(false, commandId: 3, isCommand: false)
        if view.activationAttempts != 2 {
            print("FAIL a later selection did not retry session activation:", view.activationAttempts)
            failures += 1
        }
        view.interrupt(.ended, options: .shouldResume)
    }
}
for propFirst in [false, true] {
    check("a mirrored Play cannot undo remote Pause, prop first=\(propFirst)",
          expected: [1.5, 1.5], expectedEvents: [false, true, false, true]) { view in
        let manager = NowPlayingInfoCenterManager.shared
        manager.registerPlayer(player: view.spy, videoView: view)
        defer { manager.cleanup() }

        view.renderPause(true, commandId: 0, isCommand: false)
        view.setRate(1.5)
        if propFirst { view.renderPause(false, commandId: 1) }
        else { view.bridgePause(false, commandId: 1) }
        precondition(manager.pauseFromRemote() == .success)
        if propFirst { view.bridgePause(false, commandId: 1) }
        else { view.renderPause(false, commandId: 1) }

        view.renderPause(true, commandId: 1, isCommand: false)
        view.renderPause(false, commandId: 2, isCommand: false)
    }
    check("a mirrored Pause cannot undo remote Play, prop first=\(propFirst)",
          expected: [1.5], expectedEvents: [false, true]) { view in
        let manager = NowPlayingInfoCenterManager.shared
        manager.registerPlayer(player: view.spy, videoView: view)
        defer { manager.cleanup() }

        view.renderPause(false, commandId: 0, isCommand: false)
        view.setRate(1.5)
        view.spy.starts.removeAll()
        if propFirst { view.renderPause(true, commandId: 1) }
        else { view.bridgePause(true, commandId: 1) }
        precondition(manager.playFromRemote() == .success)
        if propFirst { view.bridgePause(true, commandId: 1) }
        else { view.renderPause(true, commandId: 1) }
    }
    check("failed paired Play consumes both deliveries, prop first=\(propFirst)",
          expected: [1.75], expectedEvents: [false, false, true]) { view in
        view.renderPause(true, commandId: 0, isCommand: false)
        view.setRate(1.75)
        view.interrupt(.began)
        view.canActivate = false
        if propFirst { view.renderPause(false, commandId: 1) }
        else { view.bridgePause(false, commandId: 1) }
        view.canActivate = true
        if propFirst { view.bridgePause(false, commandId: 1) }
        else { view.renderPause(false, commandId: 1) }
        precondition(view.spy.rate == 0 && view.activationAttempts == 1)
        view.bridgePause(false, commandId: 2)
        precondition(view.activationAttempts == 2)
    }
}
for end in [false, true] {
    check("a mirrored Play cannot bypass an interruption, denied end=\(end)",
          expected: [1.75, 1.75], expectedEvents: [false, true, false, true]) { view in
        view.renderPause(true, commandId: 0, isCommand: false)
        view.setRate(1.75)
        view.bridgePause(false, commandId: 1)
        view.interrupt(.began)
        view.renderPause(false, commandId: 1)
        if end { view.interrupt(.ended, options: []) }
        view.foreground()
        precondition(view.spy.rate == 0 && view.activationAttempts == 0)
        view.bridgePause(false, commandId: 2)
        precondition(view.activationAttempts == 1)
    }
}
for propFirst in [false, true] {
    check("first command ID zero stops autoplay and is consumed once, prop first=\(propFirst)",
          expected: [1.75], expectedEvents: [true], initiallyStopped: true) { view in
        view.spy.item = nil
        view.setRate(1.75)
        if propFirst { view.renderPause(true, commandId: 0) }
        else { view.bridgePause(true, commandId: 0) }
        view.setSrc(["uri": "first"])
        view.finishQueueLoad()
        view.applyModifiers()
        view.bridgePause(false, commandId: 1)
        if propFirst { view.bridgePause(true, commandId: 0) }
        else { view.renderPause(true, commandId: 0) }
        view.renderPause(true, commandId: 0)
        if view.spy.rate == 0 { print("FAIL zero or stale Pause stopped the newer Play"); failures += 1 }
    }
}

check("an unmarked intent cannot consume an explicit Play after a missing end",
      expected: [1.75], expectedEvents: [false, true]) { view in
    view.setRate(1.75)
    view.spy.starts.removeAll()
    view.interrupt(.began)
    view.setPlaybackIntent(["paused": false, "commandId": 1])
    view.bridgePause(false, commandId: 1)
}

check("older mirrors and bridge commands cannot override rapid commands",
      expected: [1.5, 1.5, 1.5], expectedEvents: [false, true, false, true, false, true]) { view in
    view.renderPause(true, commandId: 0, isCommand: false)
    view.setRate(1.5)
    view.bridgePause(false, commandId: 1)
    view.bridgePause(true, commandId: 2)
    // React may render only the last Play after the rapid toggle.
    view.renderPause(false, commandId: 3)
    view.pauseFromCommand()
    view.renderPause(true, commandId: 2)
    view.renderPause(false, commandId: 1)
    view.bridgePause(false, commandId: 3)
    view.bridgePause(false, commandId: 4)
    view.renderPause(false, commandId: 4)
}
check("standalone bridge Play keeps later declarative Play autonomous",
      expected: [1.5, 1.5], expectedEvents: [false, true, false, true]) { view in
    view.setPaused(true)
    view.setRate(1.5)
    view.bridgePause(false)
    view.pauseFromCommand()
    view.setPaused(false)
}
check("source initialization supersedes old mirrored commands",
      expected: [1.5, 1.5], expectedEvents: [false, true, false, true]) { view in
    view.renderPause(true, commandId: 0, isCommand: false)
    view.setRate(1.5)
    view.bridgePause(false, commandId: 1)
    // Exercise the real source setter. Its deferred setup is irrelevant to
    // ordering the old callbacks against the new source's declarative state.
    view.duringSourcePreparation = {}
    view.setSrc(["uri": "replacement"])
    view.renderPause(true, commandId: 2, isCommand: false)
    view.renderPause(false, commandId: 1)
    view.bridgePause(false, commandId: 2)
    view.renderPause(false, commandId: 2, isCommand: false)
    if view.spy.rate != 0 {
        print("FAIL same-ID Play overrode the replacement's Pause")
        failures += 1
    }
    view.renderPause(false, commandId: 3, isCommand: false)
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
    precondition(view.resumeFromCommand())
    precondition(view.activationAttempts == 1)
    view.setPaused(true)
    view.interrupt(.ended, options: .shouldResume)
    view.applyModifiers()
}
check("activation failure keeps Play retryable", expected: [1]) { view in
    view.interrupt(.began)
    view.canActivate = false
    precondition(!view.resumeFromCommand())
    view.setPaused(false)
    view.applyModifiers()
    precondition(view._player?.rate == 0)
    view.canActivate = true
    precondition(view.resumeFromCommand())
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
    precondition(view.resumeFromCommand())
    view.interrupt(.ended, options: .shouldResume)
    precondition(view.activationAttempts == 1)
}
check("manual pause survives foreground, explicit Play still works", expected: [1]) { view in
    view.setPaused(true)
    view.interrupt(.began)
    view.applicationWillEnterForeground(notification: nil)
    precondition(view._player?.rate == 0)
    precondition(view.resumeFromCommand())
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
        view.exitState = .active
        callback(view)
        view.setPaused(true)
        drainMainQueue()
    }
    check("\(name) background exit preserves playing speed", expected: [1.5], expectedPlayingEvents: 0) { view in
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
for previous in [false, true] {
    for endFirst in [false, true] {
        check("queue interruption, previous=\(previous), endFirst=\(endFirst)",
              expected: endFirst ? [1.75, 1.75] : [1.75], expectedEvents: [false, true]) { view in
            view.setPlayInBackground(true)
            view.setQueue(queue)
            if previous {
                for _ in 0..<2 {
                    view.handleNextTrack()
                    view.finishQueueLoad()
                }
            }
            view.spy.starts.removeAll()
            view.interrupt(.began)
            view.setRate(1.75)
            if previous { view.handlePreviousTrack() } else { view.handleNextTrack() }
            if endFirst {
                view.interrupt(.ended, options: .shouldResume)
                view.foreground()
                precondition(view.spy.starts.isEmpty)
                view.finishQueueLoad()
            } else {
                view.finishQueueLoad()
                precondition(view.spy.starts.isEmpty)
                view.interrupt(.ended, options: .shouldResume)
            }
        }
    }
}
for previous in [false, true] {
    for order in ["clear-end-load", "end-clear-load", "clear-load-end"] {
        check("foreground queue release \(order), previous=\(previous)",
              expected: [1.75], expectedEvents: [false, true]) { view in
            view.setPlayInBackground(true)
            view.setQueue(queue)
            if previous {
                for _ in 0..<2 {
                    view.handleNextTrack()
                    view.finishQueueLoad()
                }
            }
            view.spy.starts.removeAll()
            view.interrupt(.began)
            view.setRate(1.75)
            if previous { view.handlePreviousTrack() } else { view.handleNextTrack() }
            if order == "end-clear-load" { view.interrupt(.ended, options: .shouldResume) }
            view.setQueue([])
            if order == "clear-end-load" { view.interrupt(.ended, options: .shouldResume) }
            view.foreground()
            precondition(view.spy.starts.isEmpty)
            view.finishQueueLoad()
            if order == "clear-load-end" {
                precondition(view.spy.starts.isEmpty)
                view.interrupt(.ended, options: .shouldResume)
            }
        }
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
    view.foreground()
    view.finishQueueLoad()
}
check("queue exhaustion during interruption cancels resume", expectedEvents: [false]) { view in
    view.setPlayInBackground(true)
    view.setQueue([["uri": "last"]])
    view.handleNextTrack()
    view.finishQueueLoad()
    view.spy.starts.removeAll()
    view.interrupt(.began)
    view.handleNextTrack()
    view.interrupt(.ended, options: .shouldResume)
    view.foreground()
}
check("queue replacement respects Pause during loading") { view in
    view.setPlayInBackground(true)
    view.setQueue(queue)
    view.handleNextTrack()
    view.setPaused(true)
    view.finishQueueLoad()
}
check("queue replacement continues at selected speed", expected: [1.5, 1.5], expectedPlayingEvents: 0) { view in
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

// AVKit tears down its attached player. Restore only the renderer after
// an inline transition (including cancellation), without sending Play.
func beginFullscreenExit(_ view: TestVideo) -> () -> Void {
    let observer = RCTPlayerObserver()
    let controller = AVPlayerViewController()
    observer.player = view.spy
    observer.playerViewController = controller
    controller.player = view.spy
    let restore = observer.detachPlayerForFullscreenExit(controller)!
    let secondExit = observer.detachPlayerForFullscreenExit(controller)!
    // Foreground/PiP restoration can overlap the modal and inline delegates.
    observer.restorePlayerViewController()
    secondExit()
    precondition(controller.player == nil)
    return {
        withExtendedLifetime(observer) {
            restore()
            precondition(controller.player === view.spy)
        }
    }
}

for outcome in ["playing", "already paused", "native pause", "remote pause", "denied", "allowed", "replacement"] {
    let stopped = outcome != "playing"
    let resumes = outcome == "allowed"
    check("fullscreen renderer handoff: \(outcome)", expected: resumes ? [1.75] : [],
          expectedEvents: resumes ? [false, true] : (stopped ? [false] : [])) { view in
        view.setRate(1.75)
        view.spy.starts.removeAll()
        if outcome == "already paused" { view.spy.pause() }
        let finish = beginFullscreenExit(view)
        switch outcome {
        case "native pause": view.spy.pause()
        case "remote pause": view.pauseFromCommand()
        case "denied", "allowed":
            view.interrupt(.began)
            view.interrupt(.ended, options: resumes ? .shouldResume : [])
        case "replacement":
            view.spy.pause()
            view.spy.item = ReadyItem(asset: AVMutableComposition())
        default: break
        }
        finish()
        precondition(view.spy.rate == (!stopped || resumes ? 1.75 : 0))
    }
}

check("non-repeating end disarms interruption resume", expectedEvents: [false]) { view in
    var endings = 0
    view.onVideoEnd = { _ in endings += 1 }
    view.interrupt(.began)
    view.reachEnd()
    view.interrupt(.ended, options: .shouldResume)
    view.foreground()
    precondition(endings == 1 && view.activationAttempts == 0)
}
check("a new source can play after interrupted content finishes", expected: [1.5],
      expectedEvents: [false, true]) { view in
    view.interrupt(.began)
    view.reachEnd()
    view.interrupt(.ended, options: .shouldResume)
    view.setSrc(["uri": "new-item"])
    view.finishQueueLoad()
    view.setRate(1.5)
    view.setPaused(false)
}
check("stale end cannot stop a replacement or consume its permission", expected: [1.5],
      expectedEvents: [false, true]) { view in
    let old = view.spy.currentItem!
    view.spy.item = ReadyItem(asset: AVMutableComposition())
    view.onVideoEnd = { _ in preconditionFailure("stale end reached JavaScript") }
    view.interrupt(.began)
    view.reachEnd(of: old)
    view.setRate(1.5)
    view.interrupt(.ended, options: .shouldResume)
}
check("repeat remains eligible for permitted resume", expected: [1.75],
      expectedEvents: [false, true]) { view in
    view.setRepeat(true)
    view.interrupt(.began)
    view.reachEnd()
    view.spy.item!.finishRepeat!(true)
    precondition(view.spy.rate == 0)
    view.setRate(1.75)
    view.interrupt(.ended, options: .shouldResume)
}
check("ad completion restores content at the selected speed", expected: [1.5],
      expectedEvents: [false, true]) { view in
    view.setContentPausedForAd(true)
    view.setAdPlaying(true)
    view.setRate(1.5)
    view.setAdPlaying(false)
    view.setContentPausedForAd(false)
}
check("ad completion cannot reactivate an interruption", expectedEvents: [false]) { view in
    view.setContentPausedForAd(true)
    view.interrupt(.began)
    view.setContentPausedForAd(false)
    view.setPaused(false)
    precondition(view.activationAttempts == 0)
}
check("ad fallback respects a declarative Pause", expectedEvents: [false]) { view in
    view.setPaused(true)
    view.setContentPausedForAd(false)
    view.foreground()
}
check("initial paused observation does not suppress startup", expected: [1.5], expectedEvents: [true], initiallyStopped: true) { view in
    view.setRate(1.5)
    view.applyModifiers()
}
check("waiting on the previous item does not pause a replacement", expected: [1.5], buffering: true) { view in
    view.spy.item = ReadyItem(asset: AVMutableComposition())
    view.spy.pause()
    view.setRate(1.5)
    view.spy.buffering = false
    view.applyModifiers()
}
for remote in [false, true] {
    check("Pause while buffering survives foreground, remote=\(remote)", expectedEvents: [false], buffering: true) { view in
        if remote { view.cancelInterruptionResume() }
        view.spy.pause()
        view.foreground()
        view.screenDidUnlock()
    }
}
for remote in [false, true] {
    check("second buffering stop after Play retry, remote=\(remote)",
          expected: [1.75], expectedEvents: [false, false], buffering: true) { view in
        view.interrupt(.began)
        view.setRate(1.75)
        precondition(view.resumeFromCommand())
        precondition(view.spy.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        if remote {
            view.cancelInterruptionResume()
            view.spy.pause()
        } else {
            view.interrupt(.began)
            view.interrupt(.ended, options: [])
        }
        view.foreground()
    }
}
check("waiting stop confirmed when rate settles to zero", expectedEvents: [false], buffering: true) { view in
    view.spy.pauseBeforeRateSettles()
    drainMainQueue()
    view.foreground()
}
for transientRate: Float in [0, 1.75] {
    check("transient waiting stop at \(transientRate)x does not duplicate Pause",
          expected: [1.75, 1.75], expectedEvents: [false, true, false, true]) { view in
        view.spy.transientPauseRate = transientRate
        for _ in 0..<2 {
            view.interrupt(.began)
            view.setRate(1.75)
            view.interrupt(.ended, options: .shouldResume)
        }
        drainMainQueue()
    }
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
    precondition(view.resumeFromCommand())
}
check("interrupted buffering resumes when permitted", expected: [1.5], expectedEvents: [false, true], buffering: true) { view in
    view.systemPause()
    view.interrupt(.began)
    view.setRate(1.5)
    view.spy.buffering = false
    view.interrupt(.ended, options: .shouldResume)
}
check("remote commands follow the registered player across rapid registration and rate changes",
      expected: [1.75], expectedEvents: [false, true, false]) { view in
    let manager = NowPlayingInfoCenterManager.shared
    let other = TestVideo(eventDispatcher: nil)
    other._player = PlayerSpy()
    other.setPaused(true)
    other.setRate(1.5)
    manager.registerPlayer(player: view.spy, videoView: view)
    manager.registerPlayer(player: other.spy, videoView: other)
    defer {
        manager.cleanup()
        other.removeFromSuperview()
    }

    view.interrupt(.began)
    view.setRate(1.75)
    precondition(manager.pauseFromRemote() == .success)
    view.interrupt(.ended, options: .shouldResume)
    precondition(view.spy.starts.isEmpty && other.spy.starts.isEmpty)
    precondition(manager.playFromRemote() == .success)
    precondition(manager.pauseFromRemote() == .success)

    other.setPaused(false)
    other.interrupt(.began)
    precondition(manager.pauseFromRemote() == .success)
    other.interrupt(.ended, options: .shouldResume)
    precondition(other.spy.starts == [1.5])
    precondition(manager.playFromRemote() == .success)
    precondition(other.spy.starts == [1.5, 1.5])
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
        precondition(view.resumeFromCommand() && manager.isAudioSessionActive)
    }
}
for explicit in [false, true] {
    for clearBeforeReady in [false, true] {
        check("replacement first load waits for explicit Play after shared deferral, explicit=\(explicit), cleared before ready=\(clearBeforeReady)",
              expected: [1.75], expectedEvents: [false, true], initiallyStopped: true) { view in
            let manager = AudioSessionManager.shared
            view.setDisableAudioSessionManagement(false)
            view.useRealSession = true
            view.canActivate = false
            view.spy.item = nil
            view.setRate(1.75)
            broadcastInterruption(.began) // No current item or source on this view yet.
            if explicit {
                view.bridgePause(false, commandId: 1)
                view.renderPause(false, commandId: 1)
            } else {
                view.renderPause(false, commandId: 1, isCommand: false, isRestoration: true)
            }
            let expectedAttempts = explicit ? 1 : 0
            if view.activationAttempts != expectedAttempts {
                print("FAIL unexpected recovery attempt on replacement:", view.activationAttempts)
                failures += 1
            }

            view.setSrc(["uri": "replacement"])
            view.setPlaybackHeldForLoading(true)
            if clearBeforeReady { precondition(manager.activateAudioSession(force: true)) }
            view.finishQueueLoad()
            view.applyModifiers()
            view.setPlaybackHeldForLoading(false)
            view.foreground()
            if !clearBeforeReady {
                precondition(manager.activateAudioSession(force: true))
                view.applyModifiers()
                view.foreground()
            }
            if view.spy.rate != 0 || !view.spy.starts.isEmpty {
                print("FAIL replacement started during readiness without explicit retry")
                failures += 1
                view.spy.pause()
            }
            view.canActivate = true
            view.bridgePause(false, commandId: 2)
            if view.activationAttempts != expectedAttempts + 1 {
                print("FAIL explicit retry did not activate replacement:", view.activationAttempts)
                failures += 1
            }
        }
    }
}
check("prop Play after paused interruption retries failed audio reactivation",
      expected: [1.5], expectedEvents: [false, false, true]) { view in
    view.setDisableAudioSessionManagement(false)
    view.useRealSession = true
    view.setPaused(true)
    view.setRate(1.5)
    broadcastInterruption(.began)
    broadcastInterruption(.ended, options: .shouldResume)
    view.canActivate = false
    view.setPaused(false)
    precondition(view.activationAttempts == 1 && view.spy.rate == 0)
    view.canActivate = true
    view.setPaused(false)
    precondition(view.activationAttempts == 1 && view.spy.rate == 0)
    view.setPaused(true)
    view.setPaused(false)
    precondition(view.activationAttempts == 2)
}

for outcome in ["continue", "allowed", "missing", "denied", "pause", "remote", "pip"] {
    let continues = ["continue", "allowed"].contains(outcome)
    check("source load and restoration hold: \(outcome)", expected: continues ? [1.75] : [],
          expectedEvents: continues ? [false, true] : [false]) { view in
        view.setRate(1.75)
        view.spy.starts.removeAll()
        view.setPlaybackHeldForLoading(true)
        if ["allowed", "missing", "denied"].contains(outcome) {
            view.interrupt(.began)
            if outcome != "missing" {
                view.interrupt(.ended, options: outcome == "allowed" ? .shouldResume : [])
            }
        } else if outcome == "pause" {
            view.pauseFromCommand()
        } else if outcome == "remote" {
            precondition(view.cancelInterruptionResume())
        } else if outcome == "pip" {
            view.userClosedPiP = true
            view.handlePictureInPictureExit()
        }
        view.foreground()
        precondition(view.spy.rate == 0 && view.spy.starts.isEmpty)
        view.setPlaybackHeldForLoading(false)
        precondition(view.activationAttempts == (outcome == "allowed" ? 1 : 0))
    }
}

for endBeforeInstall in [false, true] {
    for allowed in [false, true] {
        check("interrupted first load, end before install: \(endBeforeInstall), permission: \(allowed)",
              expected: allowed ? [0.75] : [], expectedEvents: allowed ? [false, true] : [false], initiallyStopped: true) { view in
            view.spy.item = nil
            view.setRate(0.75)
            view.setSrc(["uri": "first"])
            view.setPlaybackHeldForLoading(true)
            view.interrupt(.began)
            view.interrupt(.began) // Duplicate begins report the stopped intent only once.
            if endBeforeInstall { view.interrupt(.ended, options: allowed ? .shouldResume : []) }
            view.finishQueueLoad()
            if !endBeforeInstall { view.interrupt(.ended, options: allowed ? .shouldResume : []) }
            view.setPlaybackHeldForLoading(false)
            if !allowed {
                view.interrupt(.began)
                view.interrupt(.ended, options: .shouldResume)
                view.setPaused(false)
                view.foreground()
            }
        }
    }
}

// A saved-position seek keeps the initial item stopped even after ready modifiers run.
for outcome in ["missing end", "missing option", "denied", "allowed while held", "allowed after release",
                "explicit Play", "pause before", "pause during"] {
    let plays = outcome.hasPrefix("allowed") || outcome == "explicit Play"
    check("interrupted first Play held for seek: \(outcome)", expected: plays ? [1.75] : [],
          expectedEvents: plays ? [false, true] : [false],
          initiallyStopped: true) { view in
        view.spy.item = nil
        view.setRate(1.75)
        view.setPlaybackHeldForLoading(true)
        view.setSrc(["uri": "first"])
        view.finishQueueLoad()
        view.applyModifiers()
        precondition(view.spy.currentItem?.status == .readyToPlay && view.spy.starts.isEmpty)

        if outcome == "pause before" { view.pauseFromCommand() }
        view.interrupt(.began)
        view.interrupt(.began)
        view.spy.pause()
        if outcome == "pause during" { view.pauseFromCommand() }
        if outcome == "missing option" { view.interrupt(.ended) }
        if outcome == "denied" { view.interrupt(.ended, options: []) }
        if ["allowed while held", "pause before", "pause during"].contains(outcome) {
            view.interrupt(.ended, options: .shouldResume)
        }
        precondition(view.spy.starts.isEmpty)
        view.setPlaybackHeldForLoading(false)
        if outcome == "allowed after release" {
            precondition(view.spy.starts.isEmpty)
            view.interrupt(.ended, options: .shouldResume)
        } else if outcome == "explicit Play" {
            precondition(view.spy.starts.isEmpty && view.resumeFromCommand())
            view.interrupt(.ended, options: .shouldResume)
        }
    }
}

// No AVPlayer transition occurs when a first Play is cancelled during the saved-position seek.
for action in ["remote Pause", "remote toggle", "interrupted", "already paused", "Play after release"] {
    let resume = action == "remote toggle" || action == "Play after release"
    let events: [Bool] = action == "already paused" ? [] : (resume ? [false, true] : [false])
    check("native transport during first restoration seek: \(action)", expected: resume ? [1.75] : [],
          expectedEvents: events, initiallyStopped: true) { view in
        let manager = NowPlayingInfoCenterManager.shared
        defer { manager.cleanup() }
        view.spy.item = nil
        view.setRate(1.75)
        view.setPlaybackHeldForLoading(true)
        view.setSrc(["uri": "first"])
        view.finishQueueLoad()
        view.applyModifiers()
        manager.registerPlayer(player: view.spy, videoView: view)
        precondition(view.spy.rate == 0 && view.spy.starts.isEmpty)

        if action == "already paused" {
            view.setPaused(true)
            precondition(manager.pauseFromRemote() == .commandFailed)
        } else {
            if action == "interrupted" { view.interrupt(.began) }
            let status = action == "remote toggle" ? manager.toggleFromRemote() : manager.pauseFromRemote()
            precondition(status == .success && manager.pauseFromRemote() == .commandFailed)
            view.spy.pause() // A later repeated observation must not emit another stop.
            if action == "interrupted" { view.interrupt(.ended, options: .shouldResume) }
            if action == "remote toggle" { precondition(manager.toggleFromRemote() == .success) }
        }
        view.setPlaybackHeldForLoading(false)
        if action == "Play after release" {
            precondition(view.spy.starts.isEmpty && manager.playFromRemote() == .success)
        }
    }
}

// A reported loading stop can be followed by an explicit Play while the hold is still active.
for interrupted in [false, true] {
    for cancel in [false, true] {
        check("remote toggles after a reported loading stop: interruption=\(interrupted), cancel=\(cancel)",
              expected: [1.75], expectedEvents: cancel ? [false, false, true] : [false, true],
              initiallyStopped: interrupted) { view in
            let manager = NowPlayingInfoCenterManager.shared
            defer { manager.cleanup() }
            if interrupted {
                view.spy.item = nil
                view.setPlaybackHeldForLoading(true)
                view.setSrc(["uri": "first"])
                view.finishQueueLoad()
                view.applyModifiers()
                view.interrupt(.began)
                view.interrupt(.ended, options: .shouldResume)
            } else {
                view.setPlaybackHeldForLoading(true)
            }
            view.setRate(1.75)
            manager.registerPlayer(player: view.spy, videoView: view)
            precondition(!view.shouldPauseOnRemoteToggle && manager.toggleFromRemote() == .success)
            precondition(view.shouldPauseOnRemoteToggle && view.spy.starts.isEmpty)
            if cancel {
                precondition(manager.toggleFromRemote() == .success && !view.shouldPauseOnRemoteToggle)
                view.spy.pause()
                precondition(manager.pauseFromRemote() == .commandFailed)
            }
            view.setPlaybackHeldForLoading(false)
            if cancel { precondition(view.spy.starts.isEmpty && manager.playFromRemote() == .success) }
        }
    }
}

// Exercise production item installation and the readiness observer without a JS loading hold.
for outcome in ["missing", "denied", "allowed before ready", "allowed after ready", "pause before",
                "pause during", "failed activation", "explicit Play", "replacement", "ready before denied", "ready before permitted"] {
    let plays = outcome.hasPrefix("allowed") || outcome == "ready before permitted" || outcome == "explicit Play" || outcome == "replacement"
    let expectedEvents: [Bool] = plays ? [false, true] : [false]
    check("interrupted unready item: \(outcome)", expected: plays ? [1.75] : [],
          expectedEvents: expectedEvents, initiallyStopped: true) { view in
        let item = ReadyItem(asset: AVMutableComposition())
        item.simulatedStatus = .unknown
        view.preparedItem = item
        view.duringSourcePreparation = {}
        view.spy.item = nil
        view.setRate(1.75)
        view.setSrc(["uri": "first"])
        let deadline = Date(timeIntervalSinceNow: 3)
        while view.isSetSourceOngoing && Date() < deadline { drainMainQueue() }
        precondition(view.spy.item === item && view.spy.rate == 0)

        // Status KVO schedules the readiness work on the main actor.
        let applications = view.modifierApplications
        let readyBeforeBegin = outcome.hasPrefix("ready before")
        if readyBeforeBegin { item.simulatedStatus = .readyToPlay }
        if outcome == "pause before" { view.pauseFromCommand() }
        view.interrupt(.began)
        view.interrupt(.began)
        view.spy.pause() // AVPlayer can repeat its zero-rate observation during setup.
        if outcome == "pause during" { view.pauseFromCommand() }
        if outcome == "failed activation" { view.canActivate = false }
        if outcome == "replacement" {
            view.duringSourcePreparation = nil
            view.setSrc(["uri": "replacement"])
            view.finishQueueLoad()
            view.interrupt(.ended, options: .shouldResume)
            precondition(view.spy.starts.isEmpty)
            view.setPaused(false)
            return
        }
        if outcome != "allowed after ready" && outcome != "explicit Play" {
            let hint: AVAudioSession.InterruptionOptions? = outcome == "missing" ? nil :
                (outcome == "denied" || outcome == "ready before denied" ? [] : .shouldResume)
            view.interrupt(.ended, options: hint)
        }
        precondition(view.spy.starts.isEmpty)
        if !readyBeforeBegin { item.simulatedStatus = .readyToPlay }
        let readyDeadline = Date(timeIntervalSinceNow: 2)
        while view.modifierApplications == applications && Date() < readyDeadline { drainMainQueue() }
        precondition(view.modifierApplications > applications)
        if outcome == "allowed after ready" {
            precondition(view.spy.starts.isEmpty)
            view.interrupt(.ended, options: .shouldResume)
        } else if outcome == "explicit Play" {
            precondition(view.spy.starts.isEmpty && view.resumeFromCommand())
            view.interrupt(.ended, options: .shouldResume)
        } else if !plays {
            view.foreground()
        }
    }
}

check("prop Play after intervening AVKit transport", expected: [1.5, 1.5],
      expectedEvents: [false, true, false, true]) { view in
    view.setPaused(true)
    view.setRate(1.5)
    view.spy.playImmediately(atRate: 1.5)
    view.spy.pause()
    view.setPaused(false)
}
for missingEnd in [false, true] {
    check("confirmed native Play survives fullscreen renderer handoff, missing end: \(missingEnd)",
          expected: [1.75, 1.75], expectedEvents: [false, true, false, true]) { view in
        view.interrupt(.began)
        if !missingEnd { view.interrupt(.ended, options: []) }
        view.setRate(1.75)
        view.spy.playImmediately(atRate: 1.75)
        precondition(view.activationAttempts == 1)
        beginFullscreenExit(view)()
        view.interrupt(.began)
        view.interrupt(.ended, options: .shouldResume)
        precondition(view.activationAttempts == 2)
    }
}

// A dismissed modal sends will before AVKit tears down its player. Merely
// covering the controller must not finish the fullscreen transition.
final class DismissingController: RCTVideoPlayerViewController {
    var dismissing = false
    var interactive = false
    override var isInteractiveDismissal: Bool { interactive }
    override var isBeingDismissed: Bool { dismissing }
}
final class ModalEvents: RCTVideoPlayerViewControllerDelegate {
    var events: [String] = []
    func prepareForFullscreenDismissal(_ controller: AVPlayerViewController) { events.append("detach") }
    func videoPlayerViewControllerWillDismiss(playerViewController: AVPlayerViewController) { events.append("will") }
    func videoPlayerViewControllerDidDismiss(playerViewController: AVPlayerViewController) { events.append("did") }
    func videoPlayerViewControllerCancelledDismissal() { events.append("cancelled") }
}
do {
    let controller = DismissingController()
    let delegate = ModalEvents()
    controller.rctDelegate = delegate
    controller.viewWillDisappear(false)
    controller.viewDidDisappear(false)
    precondition(delegate.events.isEmpty)
    controller.dismissing = true
    controller.viewWillDisappear(false)
    precondition(delegate.events == ["detach", "will"])
    controller.viewDidDisappear(false)
    precondition(delegate.events == ["detach", "will", "did"])
    controller.interactive = true
    delegate.events = []
    controller.viewWillDisappear(false)
    controller.viewDidAppear(false)
    precondition(delegate.events == ["detach", "cancelled"])
    delegate.events = []
    controller.viewWillDisappear(false)
    controller.viewDidDisappear(false)
    precondition(delegate.events == ["detach", "will", "did"])
    print("PASS modal dismissal lifecycle")
}

for key in ["autoplay", "autoPlay"] {
    precondition(CustomMetadata([key: true]).autoPlay == true)
    precondition(CustomMetadata([key: false]).autoPlay == false)
}
precondition(CustomMetadata(["autoPlay": false, "autoplay": true]).autoPlay == false)
print("PASS background queue autoplay metadata aliases")

for outcome in ["allowed", "allowed after ad", "missing", "denied", "paused", "failed activation"] {
    let continues = outcome.hasPrefix("allowed")
    check("ad content after interruption: \(outcome)", expected: continues ? [1.5] : [],
          expectedEvents: continues ? [false, true] : [false]) { view in
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.setRate(1.5)
        view.interrupt(.began)
        if outcome == "paused" { view.pauseFromCommand() }
        if outcome == "failed activation" { view.canActivate = false }
        if outcome == "allowed after ad" { view.setContentPausedForAd(false) }
        if outcome != "missing" {
            view.interrupt(.ended, options: outcome == "denied" ? [] : .shouldResume)
        }
        if outcome != "allowed after ad" {
            precondition(view.spy.rate == 0)
            view.setContentPausedForAd(false)
        }
    }
}
for stop in ["system", "explicit", "native", "ended"] {
    check("legacy rate-zero interruption after \(stop) stop", expected: stop == "system" ? [0.75] : [],
          expectedEvents: stop == "system" ? [false, true] : [false]) { view in
        view.legacyRateNotifications = true
        view.setRate(0.75)
        view.spy.starts.removeAll()
        if stop == "native" { view.setControls(true) }
        if stop == "explicit" { view.pauseFromCommand() }
        else if stop == "ended" { view.reachEnd() }
        else { view.spy.pause() }
        if stop == "native" { view.setControls(false) }
        view.interrupt(.began)
        view.interrupt(.ended, options: .shouldResume)
    }
}
for reason in [AVAudioSession.RouteChangeReason.oldDeviceUnavailable, .unknown] {
    let disconnected = reason == .oldDeviceUnavailable
    check("legacy interruption after boxed route change \(reason.rawValue)", expected: disconnected ? [] : [1.75],
          expectedEvents: disconnected ? [false] : [false, true]) { view in
        view.legacyRateNotifications = true
        view.setRate(1.75)
        view.spy.starts.removeAll()
        var noisyEvents = 0
        view.onVideoAudioBecomingNoisy = { _ in noisyEvents += 1 }
        view.spy.pause()
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification,
                                        object: AVAudioSession.sharedInstance(),
                                        userInfo: [AVAudioSessionRouteChangeReasonKey: NSNumber(value: reason.rawValue)])
        precondition(noisyEvents == (disconnected ? 1 : 0))
        view.interrupt(.began)
        view.interrupt(.ended, options: .shouldResume)
    }
}
check("native Play and Pause during source restoration stay paused", expected: [1.5],
      expectedEvents: [false, true, false]) { view in
    view.setRate(1.5)
    view.spy.starts.removeAll()
    view.setPlaybackHeldForLoading(true)
    view.spy.playImmediately(atRate: 1.5)
    view.spy.pause()
    view.setPlaybackHeldForLoading(false)
    view.foreground()
}

for previous in [false, true] {
    check("remote Pause during real queue initialization, previous=\(previous)", expectedEvents: [false]) { view in
        let manager = NowPlayingInfoCenterManager.shared
        defer { manager.cleanup() }
        view.setPlayInBackground(true)
        view.setQueue(queue)
        if previous {
            for _ in 0..<2 { view.handleNextTrack(); view.finishQueueLoad() }
        }
        view.setShowNotificationControls(true)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        view.spy.starts.removeAll()
        var delivered = false
        view.duringSourcePreparation = {
            delivered = manager.pauseFromRemote() == .success
        }
        let old = view.spy.currentItem
        if previous { view.handlePreviousTrack() } else { view.handleNextTrack() }
        let deadline = Date(timeIntervalSinceNow: 3)
        while view.isSetSourceOngoing && Date() < deadline { drainMainQueue() }
        precondition(delivered && view.spy.currentItem !== old && view.spy.rate == 0)
        view.setShowNotificationControls(false)
    }
}

check("remote ad Pause, Play and toggle target the active ad", expected: [1.5],
      expectedEvents: [false, true]) { view in
    let manager = NowPlayingInfoCenterManager.shared
    manager.registerPlayer(player: view.spy, videoView: view)
    defer { manager.cleanup() }
    view.setContentPausedForAd(true)
    view.setAdPlaying(true)
    view.adIsPlaying = true
    view.setRate(1.5)
    precondition(manager.pauseFromRemote() == .success && !view.adIsPlaying)
    precondition(manager.playFromRemote() == .success && view.adIsPlaying)
    precondition(manager.toggleFromRemote() == .success && !view.adIsPlaying)
    precondition(manager.toggleFromRemote() == .success && view.adIsPlaying)
    precondition(view.adPauseRequests == [true, false, true, false] && view.spy.rate == 0)
    view.setContentPausedForAd(false)
}

for toggles in [1, 2] {
    check("remote ad toggle while held, count=\(toggles)", expected: [1.75],
          expectedEvents: [false, true]) { view in
        let manager = NowPlayingInfoCenterManager.shared
        manager.registerPlayer(player: view.spy, videoView: view)
        defer { manager.cleanup() }
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.adIsPlaying = true
        view.setRate(1.75)
        view.setPlaybackHeldForLoading(true)
        precondition(manager.pauseFromRemote() == .success)
        for _ in 0..<toggles { precondition(manager.toggleFromRemote() == .success) }
        precondition(!view.adIsPlaying && !view.adPauseRequests.contains(false))
        view.setPlaybackHeldForLoading(false)
        precondition(view.adIsPlaying == (toggles == 1) && view.spy.rate == 0)
        if toggles == 2 { precondition(manager.playFromRemote() == .success) }
        precondition(view.adIsPlaying && view.adPauseRequests.filter { !$0 }.count == 1)
        view.setContentPausedForAd(false)
    }
}
for stop in ["none", "user", "denied", "missing", "permitted"] {
    let continues = stop == "none" || stop == "permitted"
    check("source replacement during ad preserves content intent: \(stop)",
          expected: continues ? [1.5] : [], expectedEvents: continues ? [false, true] : [false]) { view in
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.setRate(1.5)
        if stop == "user" { view.pauseFromCommand() }
        if ["denied", "missing", "permitted"].contains(stop) { view.interrupt(.began) }
        if stop == "denied" { view.interrupt(.ended, options: []) }
        view.setSrc(["uri": "replacement"])
        view.finishQueueLoad()
        if stop == "permitted" { view.interrupt(.ended, options: .shouldResume) }
        precondition(view.spy.rate == (continues ? 1.5 : 0))
    }
}

for outcome in ["normal", "paused", "allowed", "denied", "missing", "replaced"] {
    let initiallyPaused = ["paused", "replaced"].contains(outcome)
    let startsImmediately = outcome == "normal"
    let startsAfterEnd = outcome == "allowed"
    check("deferred IMA LOADED callback: \(outcome)", expectedEvents: startsImmediately ? [] : [false]) { view in
        var starts = 0
        if initiallyPaused { view.pauseFromCommand() }
        if !initiallyPaused && !startsImmediately { view.interrupt(.began) }
        view.adDidLoad { starts += 1 }
        precondition(starts == (startsImmediately ? 1 : 0))
        if outcome == "allowed" { view.interrupt(.ended, options: .shouldResume) }
        if outcome == "denied" { view.interrupt(.ended, options: []) }
        precondition(starts == (startsImmediately || startsAfterEnd ? 1 : 0))
        if outcome == "replaced" {
            view.setSrc(["uri": "replacement"])
            view.finishQueueLoad()
            precondition(starts == 0)
        } else if !startsImmediately && !startsAfterEnd {
            precondition(view.resumeFromCommand() && starts == 1)
        }
    }
}

for outcome in ["playing", "paused", "play in browser", "stale", "allowed", "denied", "missing"] {
    check("IMA link close respects transport: \(outcome)", expectedEvents: [false]) { view in
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.adIsPlaying = true
        view.foreground()
        precondition(view.adPauseRequests.isEmpty)
        let opener = NSObject()
        view.adLinkWillOpen(opener)
        if ["paused", "play in browser"].contains(outcome) { view.pauseFromCommand() }
        if outcome == "play in browser" { precondition(view.resumeFromCommand()) }
        if ["allowed", "denied", "missing"].contains(outcome) { view.interrupt(.began) }
        if outcome == "allowed" { view.interrupt(.ended, options: .shouldResume) }
        if outcome == "denied" { view.interrupt(.ended, options: []) }
        view.foreground()
        precondition(!view.adPauseRequests.contains(false))
        view.adLinkDidClose(outcome == "stale" ? NSObject() : opener)
        let resumes = ["playing", "play in browser", "allowed"].contains(outcome)
        precondition(view.adPauseRequests.contains(false) == resumes)
        precondition(view.spy.rate == 0)
    }
}

check("paused between IMA start and content pause callback", expectedEvents: [false]) { view in
    view.adDidLoad {
        view.pauseFromCommand()
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
    }
    precondition(view.adPauseRequests.last == true)
    view.foreground()
    precondition(!view.adPauseRequests.contains(false))
}
check("permitted interruption resumes active ad without starting content", expectedEvents: [false]) { view in
    view.setContentPausedForAd(true)
    view.setAdPlaying(true)
    view.interrupt(.began)
    view.foreground()
    view.interrupt(.ended, options: .shouldResume)
    precondition(view.adPauseRequests == [true, false])
}
for outcome in ["normal", "paused", "missing", "denied", "allowed", "ad ends before interruption end", "failure"] {
    check("natural end and IMA post-roll: \(outcome)", expectedEvents: [false]) { view in
        var starts = 0
        var notified = false
        view.onContentCompleteForAds = { notified = true }
        if outcome == "paused" { view.pauseFromCommand() }
        view.reachEnd()
        precondition(notified)
        let interruptBeforeLoad = ["missing", "denied", "allowed", "failure"].contains(outcome)
        if interruptBeforeLoad { view.interrupt(.began) }
        view.adDidLoad { starts += 1 }
        if outcome == "failure" { view.canActivate = false }
        if interruptBeforeLoad && outcome != "missing" {
            view.interrupt(.ended, options: outcome == "denied" ? [] : .shouldResume)
        }
        if outcome == "normal" || outcome == "allowed" || outcome == "ad ends before interruption end" {
            precondition(starts == 1)
            view.setContentPausedForAd(true)
            view.setAdPlaying(true)
            if outcome == "ad ends before interruption end" { view.interrupt(.began) }
            view.setContentPausedForAd(false)
            view.interrupt(.ended, options: .shouldResume)
        } else {
            precondition(starts == 0)
        }
        view.foreground()
        precondition(view.spy.rate == 0)
    }
}

check("Play during post-roll startup never restarts finished content", expectedEvents: [false]) { view in
    view.onContentCompleteForAds = {}
    view.reachEnd()
    view.adDidLoad {
        view.pauseFromCommand()
        precondition(view.resumeFromCommand())
    }
    view.setContentPausedForAd(true)
    view.setAdPlaying(true)
    view.setContentPausedForAd(false)
    view.foreground()
}
check("explicit replay when no post-roll loads", expected: [1.5], expectedEvents: [false, true]) { view in
    view.onContentCompleteForAds = {}
    view.reachEnd()
    view.setRate(1.5)
    precondition(view.resumeFromCommand())
}

for outcome in ["release", "PiP first", "pause", "new denied", "failed activation", "replace"] {
    let replaces = outcome == "replace"
    check("permitted ad resume behind loading and PiP: \(outcome)", expected: replaces ? [1.5, 1.5] : [],
          expectedEvents: replaces ? [false, true] : [false]) { view in
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.adIsPlaying = true
        view.setRate(1.5)
        view.interrupt(.began)
        view.pipExit = { _ in }
        view.exitState = .active
        view.setPlaybackHeldForLoading(true)
        if outcome == "failed activation" { view.canActivate = false }
        view.interrupt(.ended, options: .shouldResume)
        precondition(view.adPauseRequests == [true])
        if outcome == "pause" { view.pauseFromCommand() }
        if outcome == "new denied" {
            view.interrupt(.began)
            view.interrupt(.ended, options: [])
        }
        if replaces {
            view.setSrc(["uri": "replacement"])
            view.finishQueueLoad()
        }
        if outcome == "PiP first" {
            view.pipExit = nil
            view.handlePictureInPictureExit()
            drainMainQueue()
            precondition(!view.adPauseRequests.contains(false))
            view.setPlaybackHeldForLoading(false)
        } else {
            view.setPlaybackHeldForLoading(false)
            precondition(!view.adPauseRequests.contains(false))
            view.pipExit = nil
            view.handlePictureInPictureExit()
            drainMainQueue()
        }
        view.setPlaybackHeldForLoading(false)
        let expectedResumes = (outcome == "release" || outcome == "PiP first") ? 1 : 0
        precondition(view.adPauseRequests.filter { !$0 }.count == expectedResumes)
    }
}

for outcome in ["allowed", "denied", "missing", "paused", "activation failed"] {
    let continues = outcome == "allowed"
    check("interruption after explicit Play recovered a paused IMA start: \(outcome)",
          expected: continues ? [1.75] : [], expectedEvents: continues ? [false, true] : [false]) { view in
        view.useRealSession = true
        view.setDisableAudioSessionManagement(false)
        view.adDidLoad {
            view.pauseFromCommand()
            view.setContentPausedForAd(true)
            view.setAdPlaying(true)
        }
        view.setRate(1.75)
        precondition(view.resumeFromCommand() && view.adIsPlaying)
        broadcastInterruption(.began)
        precondition(!view.adIsPlaying)
        if outcome == "paused" { view.pauseFromCommand() }
        if outcome == "activation failed" { view.canActivate = false }
        if outcome != "missing" { broadcastInterruption(.ended, options: outcome == "denied" ? [] : .shouldResume) }
        precondition(view.adIsPlaying == continues)
        view.setContentPausedForAd(false)
        if !continues { view.foreground() }
        precondition(view.spy.rate == (continues ? 1.75 : 0))
        // Restore the shared audio session for the next independent fixture.
        if !continues { _ = AudioSessionManager.shared.activateAudioSession(force: true) }
    }
}

for outcome in ["allowed", "denied", "missing", "Play after denied", "Play without end", "replace after allowed"] {
    let allowed = outcome == "allowed" || outcome == "replace after allowed"
    let explicitPlay = outcome.hasPrefix("Play")
    let continues = allowed || explicitPlay
    check("host-managed audio during an interrupted ad: \(outcome)",
          expected: continues ? [1.75] : [], expectedEvents: continues ? [false, true] : [false]) { view in
        let manager = AudioSessionManager.shared
        view.setDisableAudioSessionManagement(true)
        view.useRealSession = true
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.adIsPlaying = true
        view.setRate(1.75)

        broadcastInterruption(.began)
        precondition(view.adPauseRequests == [true] && view.spy.rate == 0)
        // The host, rather than the library, owns AVAudioSession activation.
        try! AVAudioSession.sharedInstance().setActive(true)
        view.foreground()
        precondition(manager.shouldDeferActivation && !view.adIsPlaying)

        if outcome != "missing" && outcome != "Play without end" {
            broadcastInterruption(.ended, options: allowed ? .shouldResume : [])
        }
        if explicitPlay {
            precondition(!view.adIsPlaying)
            precondition(view.resumeFromCommand())
        }
        precondition(view.adIsPlaying == continues && manager.shouldDeferActivation)
        precondition(view.spy.rate == 0 && view.spy.starts.isEmpty)

        if outcome == "replace after allowed" {
            view.setSrc(["uri": "replacement"])
            view.finishQueueLoad()
        } else {
            view.setContentPausedForAd(false)
        }
        if !continues { view.foreground() }
        precondition(view.spy.rate == (continues ? 1.75 : 0))
        precondition(!manager.isAudioSessionActive)
    }
}
for missingEnd in [false, true] {
    check("host keeps session ownership through content Play and cleanup, missingEnd=\(missingEnd)",
          expected: [1.5], expectedEvents: [false, true, false]) { view in
        let manager = AudioSessionManager.shared
        let session = AVAudioSession.sharedInstance()
        view.useRealSession = true
        view.setRate(1.5)
        view.spy.starts.removeAll()
        broadcastInterruption(.began)
        try! session.setCategory(.playback, mode: .spokenAudio)
        try! session.setActive(true)
        if missingEnd {
            precondition(view.resumeFromCommand())
        } else {
            broadcastInterruption(.ended, options: .shouldResume)
        }
        manager.setRemoteControlEventsActive(true)
        manager.updateAudioSessionConfiguration()
        precondition(!manager.isAudioSessionActive && session.mode == .spokenAudio)
        view.removeFromSuperview()
        manager.setRemoteControlEventsActive(false)
        precondition(!manager.isAudioSessionActive && session.mode == .spokenAudio)
    }
}

check("the host owns a shared session until the last opted-out view leaves", expected: [1], expectedEvents: [false, true, false]) { view in
    let manager = AudioSessionManager.shared
    let session = AVAudioSession.sharedInstance()
    view.useRealSession = true
    view.setDisableAudioSessionManagement(false)
    precondition(manager.isAudioSessionActive)
    let host = TestVideo(eventDispatcher: nil)
    host.setDisableAudioSessionManagement(true)
    precondition(!manager.isAudioSessionActive)
    try! session.setCategory(.playback, mode: .spokenAudio)
    try! session.setActive(true)
    broadcastInterruption(.began)
    manager.setRemoteControlEventsActive(true)
    precondition(view.resumeFromCommand())
    precondition(!manager.isAudioSessionActive && session.mode == .spokenAudio)
    manager.setRemoteControlEventsActive(false)
    host.removeFromSuperview()
    precondition(manager.isAudioSessionActive)
    view.removeFromSuperview()
    precondition(!manager.isAudioSessionActive)
}

for hold in ["loading", "PiP", "both", "user Pause", "denied", "replacement"] {
    let pip = hold == "PiP" || hold == "both"
    let resumes = ["loading", "PiP", "both"].contains(hold)
    let replaces = hold == "replacement"
    let expectedRequests = resumes ? [true, false] : (replaces ? [true] : [true, true])
    check("IMA startup interrupted by a temporary hold: \(hold)",
          expected: replaces ? [1.75] : [], expectedEvents: replaces ? [false, true] : [false],
          expectedAdRequests: expectedRequests) { view in
        view.setRate(1.75)
        view.spy.starts.removeAll()
        // The SDK started the break but has not yet requested its content hold.
        var started = false
        view.adDidLoad { started = true }
        precondition(started)
        if hold != "PiP" { view.setPlaybackHeldForLoading(true) }
        if pip {
            view.pipExit = { $0.handlePictureInPictureExit() }
            view.exitState = .active
        }
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        if hold == "user Pause" { view.pauseFromCommand() }
        if hold == "denied" {
            view.interrupt(.began)
            view.interrupt(.ended, options: [])
        }
        if replaces {
            view.setSrc(["uri": "replacement"])
            view.finishQueueLoad()
        }
        if pip {
            view.exitPictureInPicture()
            drainMainQueue()
            if hold == "both" { precondition(!view.adIsPlaying) }
        }
        view.setPlaybackHeldForLoading(false)
    }
}

for (name, callback) in pipCallbacks {
    check("\(name) user close stops the active ad", expectedEvents: [false], expectedAdRequests: [true]) { view in
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.adIsPlaying = true
        view.pipExit = callback
        view.userClosedPiP = true
        view.exitPictureInPicture()
        view.foreground()
        view.setContentPausedForAd(false)
    }
}

for outcome in ["resume", "Pause before activation", "no pending resume"] {
    let expectedRequests: [Bool] = outcome == "no pending resume" ? [] : (outcome == "resume" ? [true, false] : [true, true])
    check("inactive PiP exit before app activation: \(outcome)", expectedEvents: [false], expectedAdRequests: expectedRequests) { view in
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.adIsPlaying = true
        view.pipExit = { $0.handlePictureInPictureExit() }
        view.exitState = .inactive
        if outcome != "no pending resume" {
            view.interrupt(.began)
            view.interrupt(.ended, options: .shouldResume)
        }
        view.exitPictureInPicture()
        drainMainQueue()
        if outcome == "Pause before activation" { view.pauseFromCommand() }
        view.applicationDidBecomeActive(notification: nil)
        view.applicationDidBecomeActive(notification: nil)
    }
}

check("SDK starts playing just after loading begins", expectedEvents: [false], expectedAdRequests: [true, false]) { view in
    view.setContentPausedForAd(true)
    view.setAdPlaying(true)
    view.setPlaybackHeldForLoading(true)
    view.adIsPlaying = true
    view.pauseAdIfBlocked()
    precondition(!view.adIsPlaying)
    view.setPlaybackHeldForLoading(false)
}

check("failed AVKit PiP entry releases a held ad") { view in
    view.setControls(true)
    view.setSrc(["uri": "test"])
    view.finishQueueLoad()
    view.spy.starts.removeAll()
    let controller = view.subviews.compactMap { $0.next as? AVPlayerViewController }.first!
    let observer = controller.delegate as! RCTPlayerObserver
    observer.playerViewControllerWillStartPictureInPicture(controller)
    var starts = 0
    view.adDidLoad { starts += 1 }
    precondition(starts == 0)
    observer.playerViewController(controller, failedToStartPictureInPictureWithError: NSError(domain: "test", code: 1))
    precondition(starts == 1)
}

// Use the delegate installed on the native controls. A restore request is
// acknowledged even for a background close. Foregrounding alone can leave PiP open.
do {
    // Exercise the rate observation installed by createNewPlayer with real AVPlayer.
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000)!
    buffer.frameLength = buffer.frameCapacity
    buffer.floatChannelData![0].update(repeating: 0, count: Int(buffer.frameLength))
    do {
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    let view = TestVideo(eventDispatcher: nil)
    defer { view.removeFromSuperview() }
    view.setDisableAudioSessionManagement(true)
    view.setControls(true)
    view.setPaused(true)
    view.setRate(1.75)
    view.duringSourcePreparation = {}
    view.preparedItem = ReadyItem(asset: AVURLAsset(url: url))
    view.setSrc(["uri": url.absoluteString])
    let readyDeadline = Date(timeIntervalSinceNow: 2)
    while view.isSetSourceOngoing && Date() < readyDeadline { drainMainQueue() }
    let controller = view.subviews.compactMap { $0.next as? AVPlayerViewController }.first!
    let delegate = controller.delegate as! RCTPlayerObserver
    let player = controller.player!
    var rates: [Float] = []
    view.onPlaybackRateChange = { event in
        if let rate = event?["playbackRate"] as? NSNumber { rates.append(rate.floatValue) }
    }
    delegate.playerViewControllerWillStartPictureInPicture(controller)
    delegate.playerViewControllerDidStartPictureInPicture(controller)
    // The native Play button changes the transport directly, bypassing resumeFromCommand.
    player.playImmediately(atRate: 1)
    let rateDeadline = Date(timeIntervalSinceNow: 2)
    while player.rate != 1.75 && Date() < rateDeadline { drainMainQueue() }
    if player.rate == 1.75 && rates.contains(1.75) {
        print("PASS native PiP direct Play returns to selected speed")
    } else {
        print("FAIL native PiP direct Play returns to selected speed:", player.rate, rates)
        failures += 1
    }
    player.pause()
    delegate.playerViewControllerDidStopPictureInPicture(controller)
}
for outcome in ["return", "floating Pause", "floating Play", "X", "X then foreground", "ad return", "ad X", "ad X then foreground", "cancel", "stale"] {
    let playing = ["return", "floating Play", "cancel", "stale"].contains(outcome)
    check("native controls PiP \(outcome)", expectedPlayingEvents: outcome == "floating Play" ? 1 : 0) { view in
        view.setControls(true)
        view.setPlayInBackground(true)
        view.setSrc(["uri": "test"])
        view.finishQueueLoad()
        view.setRate(1.75)
        view.spy.starts.removeAll()
        let controller = view.subviews.compactMap { $0.next as? AVPlayerViewController }.first!
        let delegate = controller.delegate as! RCTPlayerObserver
        var events: [Bool] = []
        view.onPictureInPictureStatusChanged = { event in events.append(event!["isActive"] as! Bool) }
        if outcome == "floating Play" { view.pauseFromCommand() }
        let ad = outcome.hasPrefix("ad")
        if ad {
            view.setContentPausedForAd(true)
            view.setAdPlaying(true)
            view.adIsPlaying = true
        }
        delegate.playerViewControllerWillStartPictureInPicture(controller)
        precondition(view.isPictureInPictureActive())
        if outcome == "cancel" {
            delegate.playerViewControllerDidStopPictureInPicture(controller)
            delegate.playerViewControllerDidStartPictureInPicture(controller)
            delegate.playerViewControllerDidStopPictureInPicture(controller)
            precondition(events.isEmpty && !view.isPictureInPictureActive())
        } else {
            delegate.playerViewControllerDidStartPictureInPicture(controller)
            view.applicationWillResignActive(notification: nil)
            view.applicationDidEnterBackground(notification: nil)
            precondition(controller.player === view.spy)
            if outcome == "floating Pause" { view.spy.pause() }
            if outcome == "floating Play" { view.spy.rate = 1.75 }
            if outcome == "stale" {
                let old = controller
                view.setControls(false)
                view.setControls(true)
                delegate.playerViewControllerDidStartPictureInPicture(old)
                delegate.playerViewControllerDidStopPictureInPicture(old)
                delegate.playerViewController(old, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { precondition(!$0) })
                precondition(events == [true, false] && !view.isPictureInPictureActive())
            } else {
                delegate.playerViewController(controller, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { precondition($0) })
                let closed = outcome.contains("X")
                let foreground = !closed || outcome.hasSuffix("foreground")
                if closed { delegate.playerViewControllerWillStopPictureInPicture(controller) }
                let requests = view.spy.starts
                if foreground { view.applicationWillEnterForeground(notification: nil) }
                if closed { precondition(view.spy.starts == requests) }
                if !closed { delegate.playerViewControllerWillStopPictureInPicture(controller) }
                delegate.playerViewControllerDidStopPictureInPicture(controller)
                delegate.playerViewControllerDidStopPictureInPicture(controller)
                if foreground {
                    if ad { precondition(!view.adIsPlaying) }
                    view.exitState = .active
                    view.applicationDidBecomeActive(notification: nil)
                }
                drainMainQueue()
                precondition(events == [true, false] && !view.isPictureInPictureActive())
                if ad { precondition(view.adIsPlaying == !closed) }
            }
        }
        precondition(view.spy.rate == (playing ? 1.75 : 0))
        precondition(view.spy.starts.allSatisfy { $0 == 1.75 })
        view.spy.starts.removeAll()
    }
}

for returns in [false, true] {
    for ad in [false, true] {
        check("native PiP above the active app: return=\(returns), ad=\(ad)",
              expectedPlayingEvents: returns && !ad ? 1 : 0) { view in
            view.setControls(true)
            view.setPlayInBackground(true)
            view.setSrc(["uri": "test"])
            view.finishQueueLoad()
            view.setRate(1.75)
            let controller = view.subviews.compactMap { $0.next as? AVPlayerViewController }.first!
            let delegate = controller.delegate as! RCTPlayerObserver
            if ad {
                view.setContentPausedForAd(true)
                view.setAdPlaying(true)
                view.adIsPlaying = true
            }
            delegate.playerViewControllerWillStartPictureInPicture(controller)
            delegate.playerViewControllerDidStartPictureInPicture(controller)
            view.applicationDidEnterBackground(notification: nil)
            view.applicationWillEnterForeground(notification: nil)
            view.exitState = .active
            view.applicationDidBecomeActive(notification: nil)
            view.interrupt(.began)
            view.spy.starts.removeAll()
            if returns {
                delegate.playerViewController(controller, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { precondition($0) })
            }
            delegate.playerViewControllerWillStopPictureInPicture(controller)
            view.interrupt(.ended, options: .shouldResume)
            if !returns { precondition(view.spy.starts.isEmpty && !view.adIsPlaying) }
            delegate.playerViewControllerDidStopPictureInPicture(controller)
            drainMainQueue()
            precondition(view.spy.rate == (returns && !ad ? 1.75 : 0) && view.adIsPlaying == (returns && ad))
            precondition(view.spy.starts.allSatisfy { $0 == 1.75 })
            view.spy.starts.removeAll()
        }
    }
}

// Drive the actual AVPlayerLayer PiP delegate installed by RCTVideo.
for outcome in ["failure", "restore", "loading", "user close", "user Pause", "denied", "replacement"] {
    let shouldResume = ["failure", "restore", "loading"].contains(outcome)
    let expectsSecondPause = ["user close", "user Pause", "denied"].contains(outcome)
    let adRequests: [Bool] = shouldResume ? [true, false] : (expectsSecondPause ? [true, true] : [true])
    check("layer PiP preserves active ad intent: \(outcome)",
          expected: outcome == "replacement" ? [1.75, 1.75] : [],
          expectedEvents: outcome == "replacement" ? [false, true] : [false], expectedAdRequests: adRequests) { view in
        view.setRate(1.75)
        view.spy.starts.removeAll()
        let layer = AVPlayerLayer(player: view.spy)
        let wrapper = view.initPictureinPicture()!
        wrapper.setupPipController(layer)
        let controller = wrapper._pipController!
        let delegate = controller.delegate!
        var statuses: [Bool] = []
        view.onPictureInPictureStatusChanged = { event in
            if let active = event?["isActive"] as? Bool { statuses.append(active) }
        }
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.adIsPlaying = true
        delegate.pictureInPictureControllerWillStartPictureInPicture?(controller)
        // IMA may independently pause before the didStart callback.
        view.adIsPlaying = false
        if outcome == "failure" {
            delegate.pictureInPictureController?(controller, failedToStartPictureInPictureWithError: NSError(domain: "test", code: 1))
            precondition(statuses.isEmpty)
            return
        }
        delegate.pictureInPictureControllerDidStartPictureInPicture?(controller)
        if outcome == "user Pause" { view.pauseFromCommand() }
        if outcome == "denied" {
            view.interrupt(.began)
            view.interrupt(.ended, options: [])
        }
        if outcome == "replacement" {
            view.setSrc(["uri": "replacement"])
            view.finishQueueLoad()
        }
        if outcome == "loading" { view.setPlaybackHeldForLoading(true) }
        view.exitState = .active
        view.userClosedPiP = outcome == "user close"
        delegate.pictureInPictureControllerDidStopPictureInPicture?(controller)
        drainMainQueue()
        if outcome == "loading" {
            precondition(!view.adIsPlaying)
            view.setPlaybackHeldForLoading(false)
        }
        precondition(statuses == [true, false])
    }
}

check("layer PiP ignores old controller callbacks and releases a deferred ad once") { view in
    let wrapper = view.initPictureinPicture()!
    wrapper.setupPipController(AVPlayerLayer(player: view.spy))
    let old = wrapper._pipController!
    let oldDelegate = old.delegate!
    oldDelegate.pictureInPictureControllerWillStartPictureInPicture?(old)
    var starts = 0
    view.adDidLoad { starts += 1 }
    precondition(starts == 0)
    wrapper.setupPipController(AVPlayerLayer(player: view.spy))
    precondition(starts == 1)
    let replacement = wrapper._pipController!
    let delegate = replacement.delegate!
    delegate.pictureInPictureControllerWillStartPictureInPicture?(replacement)
    view.adDidLoad { starts += 1 }
    oldDelegate.pictureInPictureControllerDidStopPictureInPicture?(old)
    oldDelegate.pictureInPictureController?(old, failedToStartPictureInPictureWithError: NSError(domain: "test", code: 1))
    precondition(starts == 1)
    delegate.pictureInPictureController?(replacement, failedToStartPictureInPictureWithError: NSError(domain: "test", code: 1))
    precondition(starts == 2)
}

check("AVKit records ad intent even if its SDK already paused", expectedEvents: [false], expectedAdRequests: [true, false]) { view in
    view.setControls(true)
    view.setSrc(["uri": "test"])
    view.finishQueueLoad()
    view.spy.starts.removeAll()
    let controller = view.subviews.compactMap { $0.next as? AVPlayerViewController }.first!
    let observer = controller.delegate as! RCTPlayerObserver
    view.setContentPausedForAd(true)
    view.setAdPlaying(true)
    view.adIsPlaying = false
    observer.playerViewControllerWillStartPictureInPicture(controller)
    observer.playerViewController(controller, failedToStartPictureInPictureWithError: NSError(domain: "test", code: 1))
    precondition(view.adIsPlaying)
}

for pauseBeforeActive in [false, true] {
    check("layer PiP foreground stop waits for activation, Pause=\(pauseBeforeActive)",
          expectedEvents: [false], expectedAdRequests: pauseBeforeActive ? [true, true] : [true, false]) { view in
        view.setPlayInBackground(true)
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.adIsPlaying = true
        let wrapper = view.initPictureinPicture()!
        wrapper.setupPipController(AVPlayerLayer(player: view.spy))
        let controller = wrapper._pipController!
        let delegate = controller.delegate!
        delegate.pictureInPictureControllerWillStartPictureInPicture?(controller)
        delegate.pictureInPictureControllerDidStartPictureInPicture?(controller)
        view.pipExit = { _ in delegate.pictureInPictureControllerDidStopPictureInPicture?(controller) }
        view.exitState = .background
        view.applicationWillEnterForeground(notification: nil)
        drainMainQueue()
        precondition(!view.adIsPlaying)
        if pauseBeforeActive { view.pauseFromCommand() }
        view.applicationDidBecomeActive(notification: nil)
        view.applicationDidBecomeActive(notification: nil)
    }
}

for outcome in ["at activation", "OS stops before activation", "X then foreground"] {
    check("layer PiP foreground stop \(outcome)", expectedEvents: [false],
          expectedAdRequests: outcome == "X then foreground" ? [true, true] : [true, false]) { view in
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.adIsPlaying = true
        let wrapper = view.initPictureinPicture()!
        wrapper.setupPipController(AVPlayerLayer(player: view.spy))
        let controller = wrapper._pipController!
        let delegate = controller.delegate!
        delegate.pictureInPictureControllerWillStartPictureInPicture?(controller)
        delegate.pictureInPictureControllerDidStartPictureInPicture?(controller)
        if outcome == "X then foreground" { delegate.pictureInPictureControllerWillStopPictureInPicture?(controller) }
        var requests = 0
        func completeStop() {
            view.userClosedPiP = !wrapper.isProgrammaticExit()
            delegate.pictureInPictureControllerDidStopPictureInPicture?(controller)
        }
        view.pipExit = { _ in
            requests += 1
            wrapper.exitPictureInPicture()
            completeStop()
        }
        view.applicationWillEnterForeground(notification: nil)
        precondition(requests == 0 && !view.adIsPlaying)
        precondition(wrapper.isProgrammaticExit() == (outcome != "X then foreground"))
        if outcome != "at activation" {
            view.pipExit = nil
            completeStop()
            drainMainQueue()
            precondition(!view.adIsPlaying)
        }
        view.exitState = .active
        view.applicationDidBecomeActive(notification: nil)
        view.applicationDidBecomeActive(notification: nil)
        drainMainQueue()
        precondition(requests == (outcome == "at activation" ? 1 : 0))
    }
}

check("restoration acknowledgement follows the requesting PiP delegate") { view in
    let wrapper = view.initPictureinPicture()!
    wrapper.setupPipController(AVPlayerLayer(player: view.spy))
    let layerController = wrapper._pipController!
    var acknowledgements = 0
    view.onRestoreUserInterfaceForPictureInPictureStop = { _ in
        view.setRestoreUserInterfaceForPIPStopCompletionHandler(true)
    }
    layerController.delegate?.pictureInPictureController?(layerController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: {
        precondition($0)
        acknowledgements += 1
    })
    view.setControls(true)
    view.setSrc(["uri": "test"])
    view.finishQueueLoad()
    view.spy.starts.removeAll()
    let avkit = view.subviews.compactMap { $0.next as? AVPlayerViewController }.first!
    avkit.delegate?.playerViewController?(avkit, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: {
        precondition($0)
        acknowledgements += 1
    })
    view.setRestoreUserInterfaceForPIPStopCompletionHandler(true)
    precondition(acknowledgements == 2)
    view.onRestoreUserInterfaceForPictureInPictureStop = nil
    avkit.delegate?.playerViewController?(avkit, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: {
        precondition($0)
        acknowledgements += 1
    })
    precondition(acknowledgements == 3)
}

check("explicit PiP entry follows the current renderer when controls change") { view in
    view.setSrc(["uri": "test"])
    view.finishQueueLoad()
    view.setRate(1.75)
    view.spy.starts.removeAll()
    let pip = view.initPictureinPicture()!
    let old = pip._pipController!
    view.setControls(true)
    precondition(old.delegate == nil && pip._pipController == nil)
    let native = view.subviews.compactMap { $0.next as? AVPlayerViewController }.first!
    precondition(!native.allowsPictureInPicturePlayback)
    view.enterPictureInPicture()
    precondition(native.allowsPictureInPicturePlayback && native.canStartPictureInPictureAutomaticallyFromInline)
    view.setControls(false)
    view.enterPictureInPicture()
    let new = pip._pipController!
    precondition(new !== old && new.playerLayer.superlayer === view.layer)
    precondition(view.spy.rate == 1.75)
}

for stopping in [false, true] {
    check("unmount answers a layer PiP restoration once, stopping=\(stopping)") { view in
        view.setSrc(["uri": "test"])
        view.finishQueueLoad()
        view.spy.starts.removeAll()
        let pip = view.initPictureinPicture()!
        let controller = pip._pipController!
        let delegate = controller.delegate!
        delegate.pictureInPictureControllerWillStartPictureInPicture?(controller)
        delegate.pictureInPictureControllerDidStartPictureInPicture?(controller)
        if stopping { delegate.pictureInPictureControllerWillStopPictureInPicture?(controller) }
        view.onRestoreUserInterfaceForPictureInPictureStop = { _ in }
        var answers: [Bool] = []
        delegate.pictureInPictureController?(controller, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: {
            answers.append($0)
        })
        var starts = 0
        view.adDidLoad { starts += 1 }
        precondition(answers.isEmpty && starts == 0)
        view.removeFromSuperview()
        view.setRestoreUserInterfaceForPIPStopCompletionHandler(true)
        delegate.pictureInPictureControllerDidStopPictureInPicture?(controller)
        precondition(pip._pipController == nil && answers == [false] && starts == 0)
    }
}

for isUserClose in [false, true] {
    check("layer PiP waits for AVKit to finish stopping, user close=\(isUserClose)", expectedEvents: [false],
          expectedAdRequests: isUserClose ? [true, true] : [true, false]) { view in
        view.setContentPausedForAd(true)
        view.setAdPlaying(true)
        view.adIsPlaying = true
        let wrapper = view.initPictureinPicture()!
        wrapper.setupPipController(AVPlayerLayer(player: view.spy))
        let controller = wrapper._pipController!
        let delegate = controller.delegate!
        var statuses: [Bool] = []
        view.onPictureInPictureStatusChanged = { event in
            if let active = event?["isActive"] as? Bool { statuses.append(active) }
        }
        delegate.pictureInPictureControllerWillStartPictureInPicture?(controller)
        delegate.pictureInPictureControllerDidStartPictureInPicture?(controller)
        if isUserClose { delegate.pictureInPictureControllerWillStopPictureInPicture?(controller) }
        wrapper.exitPictureInPicture()
        precondition(wrapper._pipController === controller && statuses == [true])
        precondition(wrapper.isProgrammaticExit() == !isUserClose)
        view.userClosedPiP = !wrapper.isProgrammaticExit()
        view.exitState = .active
        delegate.pictureInPictureControllerDidStopPictureInPicture?(controller)
        drainMainQueue()
        precondition(statuses == [true, false] && !wrapper.isProgrammaticExit())
    }
}

for outcome in ["X during interruption", "X before foreground", "return during interruption"] {
    let returning = outcome.hasPrefix("return")
    check("layer PiP content \(outcome)", expectedPlayingEvents: returning ? 1 : 0) { view in
        view.userClosedPiP = nil // Use the layer delegate's actual stop disposition.
        view.setSrc(["uri": "test"])
        view.finishQueueLoad()
        view.setRate(1.75)
        view.setPlayInBackground(true)
        view.spy.starts.removeAll()
        let wrapper = view.initPictureinPicture()!
        let controller = wrapper._pipController!
        let delegate = controller.delegate!
        delegate.pictureInPictureControllerWillStartPictureInPicture?(controller)
        delegate.pictureInPictureControllerDidStartPictureInPicture?(controller)
        let interrupted = outcome != "X before foreground"
        if interrupted { view.interrupt(.began) }
        if returning { view.applicationWillEnterForeground(notification: nil) }
        delegate.pictureInPictureControllerWillStopPictureInPicture?(controller)
        if interrupted { view.interrupt(.ended, options: .shouldResume) }
        if !returning {
            view.applicationWillEnterForeground(notification: nil)
            view.applicationDidBecomeActive(notification: nil)
            precondition(view.spy.starts.isEmpty)
        }
        delegate.pictureInPictureControllerDidStopPictureInPicture?(controller)
        drainMainQueue()
        precondition(view.spy.rate == (returning ? 1.75 : 0))
        precondition(view.spy.starts.allSatisfy { $0 == 1.75 })
        view.spy.starts.removeAll()
    }
}

for outcome in ["return", "X", "failed", "no start", "early failure", "change preference", "replace"] {
    check("one-off native PiP restores automatic-entry preference on \(outcome)") { view in
        view.setControls(true)
        view.setSrc(["uri": "test"])
        view.finishQueueLoad()
        view.setRate(1.75)
        view.spy.starts.removeAll()
        let controller = view.subviews.compactMap { $0.next as? AVPlayerViewController }.first!
        let delegate = controller.delegate as! RCTPlayerObserver
        view.enterPictureInPicture()
        precondition(controller.allowsPictureInPicturePlayback && controller.canStartPictureInPictureAutomaticallyFromInline)
        if outcome == "no start" {
            view.applicationDidBecomeActive(notification: nil)
        } else if outcome == "early failure" {
            delegate.playerViewController(controller, failedToStartPictureInPictureWithError: NSError(domain: "test", code: 1))
        } else {
            delegate.playerViewControllerWillStartPictureInPicture(controller)
            if outcome == "failed" {
                delegate.playerViewController(controller, failedToStartPictureInPictureWithError: NSError(domain: "test", code: 1))
            } else {
                delegate.playerViewControllerDidStartPictureInPicture(controller)
                if outcome == "replace" {
                    view.setControls(false)
                    view.setControls(true)
                    delegate.playerViewControllerDidStopPictureInPicture(controller)
                    let new = view.subviews.compactMap { $0.next as? AVPlayerViewController }.first!
                    precondition(!controller.canStartPictureInPictureAutomaticallyFromInline)
                    precondition(new !== controller && !new.canStartPictureInPictureAutomaticallyFromInline)
                    return
                }
                if outcome == "change preference" { view.setEnterPictureInPictureOnLeave(true) }
                if outcome != "X" {
                    view.applicationWillEnterForeground(notification: nil)
                    delegate.playerViewController(controller, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { precondition($0) })
                }
                delegate.playerViewControllerWillStopPictureInPicture(controller)
                delegate.playerViewControllerDidStopPictureInPicture(controller)
            }
        }
        drainMainQueue()
        let enabled = outcome == "change preference"
        precondition(controller.canStartPictureInPictureAutomaticallyFromInline == enabled)
        precondition(controller.allowsPictureInPicturePlayback == enabled)
        precondition(view.spy.rate == (outcome == "X" ? 0 : 1.75))
        precondition(view.spy.starts.allSatisfy { $0 == 1.75 })
        view.spy.starts.removeAll()
        view.enterPictureInPicture()
        precondition(controller.allowsPictureInPicturePlayback)
    }
}

check("one-off layer PiP leaves automatic entry disabled, including after failure or reentry") { view in
    view.setSrc(["uri": "test"])
    view.finishQueueLoad()
    view.setRate(1.75)
    view.spy.starts.removeAll()
    view.enterPictureInPicture()
    let wrapper = view.initPictureinPicture()!
    let controller = wrapper._pipController!
    precondition(!controller.canStartPictureInPictureAutomaticallyFromInline)
    let delegate = controller.delegate!
    delegate.pictureInPictureControllerWillStartPictureInPicture?(controller)
    delegate.pictureInPictureController?(controller, failedToStartPictureInPictureWithError: NSError(domain: "test", code: 1))
    view.enterPictureInPicture()
    delegate.pictureInPictureControllerWillStartPictureInPicture?(controller)
    delegate.pictureInPictureControllerDidStartPictureInPicture?(controller)
    view.setEnterPictureInPictureOnLeave(true)
    precondition(controller.canStartPictureInPictureAutomaticallyFromInline)
    view.setEnterPictureInPictureOnLeave(false)
    precondition(!controller.canStartPictureInPictureAutomaticallyFromInline)
    view.applicationWillEnterForeground(notification: nil)
    delegate.pictureInPictureControllerWillStopPictureInPicture?(controller)
    delegate.pictureInPictureControllerDidStopPictureInPicture?(controller)
    drainMainQueue()
    precondition(!controller.canStartPictureInPictureAutomaticallyFromInline && view.spy.rate == 1.75)
    precondition(view.spy.starts.allSatisfy { $0 == 1.75 })
    view.spy.starts.removeAll()
}

exit(failures == 0 ? 0 : 1)
