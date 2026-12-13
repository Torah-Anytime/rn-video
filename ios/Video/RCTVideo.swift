import AVFoundation
import AVKit
import Foundation
import React

#if USE_GOOGLE_IMA
    import GoogleInteractiveMediaAds
#endif

class RCTVideo: UIView, RCTVideoPlayerViewControllerDelegate,
    RCTPlayerObserverHandler
{

    var _player: AVPlayer?
    private var _playerItem: AVPlayerItem?
    private weak var _itemAwaitingInitialModifiers: AVPlayerItem?
    private var _source: VideoSource?
    private var _playerLayer: AVPlayerLayer?
    private var _chapters: [Chapter]?
    private var _playerViewController: RCTVideoPlayerViewController?
    private var _videoURL: NSURL?
    private var _eventDispatcher: RCTEventDispatcher?

    private var _videoQueue: [NSDictionary] = []
    private var _currentQueueIndex: Int = 0
    private weak var _outgoingQueueItem: AVPlayerItem?
    var _isQueueMode: Bool = false

    private var _videoLoadStarted = false
    private var _pendingSeek = false
    private var _pendingSeekTime: Float = 0.0
    private var _lastSeekTime: Float = 0.0
    private var _controls = false
    private var _muted = false
    private var _paused = false
    // Only a declarative Pause arms a subsequent paused=false as a Play request.
    private var _pausedByProp = false
    private var _lastPlaybackCommandId = -Double.infinity
    private var _playbackHeldForLoading = false
    private weak var _itemPausedForLoading: AVPlayerItem?
    private var _repeat = false
    private var _isPlaying = false
    private weak var _waitingItem: AVPlayerItem?
    private weak var _lastPausedItem: AVPlayerItem?
    private var _playbackStalled = false
    private var _isBuffering = false {
        didSet {
            onVideoBuffer?([
                "isBuffering": _isBuffering, "target": reactTag as Any,
            ])
        }
    }

    var _audioOutput: String = "speaker"
    private var _volume: Float = 1.0
    private var _rate: Float = 1.0

    // Public getter for rate (used by NowPlayingInfoCenterManager)
    func getRate() -> Float {
        return _rate
    }
    private var _maxBitRate: Float?
    private var _automaticallyWaitsToMinimizeStalling = true
    private var _allowsExternalPlayback = true
    var _playInBackground = false
    private var _preventsDisplaySleepDuringVideoPlayback = true
    private var _preferredForwardBufferDuration: Float = 0.0
    private var _playWhenInactive = false
    var _ignoreSilentSwitch: String = "inherit"
    var _mixWithOthers: String = "inherit"
    var _disableAudioSessionManagement: Bool = false
    var _showNotificationControls = false

    private var _audioSessionInterrupted = false
    private var _interruptedBeforeFirstItem = false
    private var _playbackAwaitingSessionActivation = false
    // Session activation is still required after an end that did not authorize playback.
    private weak var _itemNeedingReactivation: AVPlayerItem?
    private weak var _interruptedItem: AVPlayerItem?
    private weak var _rateChangeCandidate: AVPlayerItem?
    private var _restorePlayerOnCancelledDismissal: (() -> Void)?
    private var _modalDismissalStarted = false
    private var _modalDismissalAnnounced = false
    private var _explicitlyPaused = false

    private var nowPlayingUpdateTimer: Timer?
    private var isNowPlayingRegistered = false

    private var _resizeMode: String = "cover"
    private var _fullscreen = false
    private var _fullscreenAutorotate = true
    private var _fullscreenOrientation: String = "all"
    private var _fullscreenPlayerPresented = false
    private var _fullscreenUncontrolPlayerPresented = false
    private var _filterName: String!
    private var _filterEnabled = false
    private var _presentingViewController: UIViewController?
    private var _startPosition: Float64 = -1

    private var _selectedTextTrackCriteria: SelectedTrackCriteria = .none()
    private var _selectedAudioTrackCriteria: SelectedTrackCriteria = .none()

    private var _enterPictureInPictureOnLeave = false {
        didSet {
            updatePictureInPictureSettings()
        }
    }
    private var _pip: RCTPictureInPicture?
    private var _returningFromPictureInPicture = false

    private var _lastBitrate = -2.0
    private var _didRequestAds = false
    private var _adPlaying = false
    private enum AdContent {
        case resumeAfterBreak(AVPlayerItem)
        case postroll(AVPlayerItem, loaded: Bool)

        var item: AVPlayerItem {
            switch self {
            case let .resumeAfterBreak(item), let .postroll(item, _): return item
            }
        }
    }

    private enum PendingAdPlayback {
        case start(() -> Void)
        case resume
    }

    private var _adContent: AdContent?
    private var _pendingAdPlayback: PendingAdPlayback?
    private weak var _adLinkOpener: NSObject?

    private let instanceId = UUID().uuidString
    private lazy var _drmManager: DRMManagerSpec? = ReactNativeVideoManager
        .shared.getDRMManager()
    private var _playerObserver: RCTPlayerObserver = .init()

    #if USE_VIDEO_CACHING
        private let _videoCache: RCTVideoCachingHandler = .init()
    #endif

    #if USE_GOOGLE_IMA
        private var _imaAdsManager: RCTIMAAdsManager?
        private var _contentPlayhead: IMAAVPlayerContentPlayhead?
    #endif

    var isSetSourceOngoing = false
    var nextSource: NSDictionary?

    @objc var onVideoLoadStart: RCTDirectEventBlock?
    @objc var onVideoLoad: RCTDirectEventBlock?
    @objc var onVideoBuffer: RCTDirectEventBlock?
    @objc var onVideoError: RCTDirectEventBlock?
    @objc var onVideoProgress: RCTDirectEventBlock?
    @objc var onVideoBandwidthUpdate: RCTDirectEventBlock?
    @objc var onVideoSeek: RCTDirectEventBlock?
    @objc var onVideoEnd: RCTDirectEventBlock?
    @objc var onTimedMetadata: RCTDirectEventBlock?
    @objc var onVideoAudioBecomingNoisy: RCTDirectEventBlock?
    @objc var onVideoFullscreenPlayerWillPresent: RCTDirectEventBlock?
    @objc var onVideoFullscreenPlayerDidPresent: RCTDirectEventBlock?
    @objc var onVideoFullscreenPlayerWillDismiss: RCTDirectEventBlock?
    @objc var onVideoFullscreenPlayerDidDismiss: RCTDirectEventBlock?
    @objc var onReadyForDisplay: RCTDirectEventBlock?
    @objc var onPlaybackStalled: RCTDirectEventBlock?
    @objc var onPlaybackResume: RCTDirectEventBlock?
    @objc var onPlaybackRateChange: RCTDirectEventBlock?
    @objc var onVolumeChange: RCTDirectEventBlock?
    @objc var onVideoPlaybackStateChanged: RCTDirectEventBlock?
    @objc var onVideoExternalPlaybackChange: RCTDirectEventBlock?
    @objc var onPictureInPictureStatusChanged: RCTDirectEventBlock?
    @objc var onRestoreUserInterfaceForPictureInPictureStop:
        RCTDirectEventBlock?
    @objc var onGetLicense: RCTDirectEventBlock?
    @objc var onReceiveAdEvent: RCTDirectEventBlock?
    @objc var onTextTracks: RCTDirectEventBlock?
    @objc var onAudioTracks: RCTDirectEventBlock?
    @objc var onTextTrackDataChanged: RCTDirectEventBlock?
    @objc var onNextTrack: RCTDirectEventBlock?
    @objc var onPreviousTrack: RCTDirectEventBlock?

    init(eventDispatcher: RCTEventDispatcher!) {
        super.init(frame: CGRect(x: 0, y: 0, width: 100, height: 100))

        _eventDispatcher = eventDispatcher

        setupManagers()
        setupNotificationObservers()

        _playerObserver._handlers = self
        #if USE_VIDEO_CACHING
            _videoCache.playerItemPrepareText = playerItemPrepareText
        #endif
    }

    required init?(coder aDecoder: NSCoder) {
        super.init(coder: aDecoder)
    }

    deinit {
        cleanup()
    }

    private func setupManagers() {
        ReactNativeVideoManager.shared.registerView(newInstance: self)
        AudioSessionManager.shared.registerView(view: self)


        #if os(iOS)
            if _enterPictureInPictureOnLeave {
                initPictureinPicture()
            }
        #endif
    }

    private func setupNotificationObservers() {
        let notificationObservers = [
            (
                UIApplication.willResignActiveNotification,
                #selector(applicationWillResignActive)
            ),
            (
                UIApplication.didBecomeActiveNotification,
                #selector(applicationDidBecomeActive)
            ),
            (
                UIApplication.didEnterBackgroundNotification,
                #selector(applicationDidEnterBackground)
            ),
            (
                UIApplication.willEnterForegroundNotification,
                #selector(applicationWillEnterForeground)
            ),
            (
                UIApplication.protectedDataWillBecomeUnavailableNotification,
                #selector(screenWillLock)
            ),
            (
                UIApplication.protectedDataDidBecomeAvailableNotification,
                #selector(screenDidUnlock)
            ),
            (
                AVAudioSession.routeChangeNotification,
                #selector(audioRouteChanged)
            ),
            (
                AVAudioSession.interruptionNotification,
                #selector(audioSessionInterruption)
            ),
            (
                NSNotification.Name("RCTVideo.nextTrack"),
                #selector(handleNextTrack)
            ),
            (
                NSNotification.Name("RCTVideo.previousTrack"),
                #selector(handlePreviousTrack)
            ),
        ]

        if #available(iOS 15.0, tvOS 15.0, *) {
            NotificationCenter.default.addObserver(
                self, selector: #selector(playerRateDidChange),
                name: AVPlayer.rateDidChangeNotification, object: nil
            )
        }

        for (name, selector) in notificationObservers {
            NotificationCenter.default.addObserver(
                self,
                selector: selector,
                name: name,
                object: nil
            )
        }

        #if os(iOS)
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleRotation),
                name: UIDevice.orientationDidChangeNotification,
                object: nil
            )
        #endif
    }

    private func cleanup() {
        #if USE_GOOGLE_IMA
            _imaAdsManager?.releaseAds()
            _imaAdsManager = nil
        #endif

        AudioSessionManager.shared.unregisterView(view: self)
        NotificationCenter.default.removeObserver(self)
        removePlayerLayer()
        _playerObserver.clearPlayer()

        cleanupNowPlaying()

        #if os(iOS)
            _pip = nil
        #endif

        ReactNativeVideoManager.shared.unregisterView(newInstance: self)
    }

    private func scheduleNowPlayingUpdate() {
        nowPlayingUpdateTimer?.invalidate()
        nowPlayingUpdateTimer = nil

        guard _showNotificationControls else {
            // Only clear if we're turning off notification controls
            if !_showNotificationControls {
                cleanupNowPlaying()
            }
            return
        }

        nowPlayingUpdateTimer = Timer.scheduledTimer(
            withTimeInterval: 0.2,
            repeats: false
        ) { [weak self] _ in
            self?.updateNowPlayingIfNeeded()
        }
    }

    private func updateNowPlayingIfNeeded() {
        guard _showNotificationControls,
            let player = _player,
            player.currentItem?.status == .readyToPlay
        else {
            // Don't cleanup if we're just waiting for player to be ready
            return
        }

        // Always re-register to ensure current player takes precedence
        NowPlayingInfoCenterManager.shared.registerPlayer(
            player: player,
            videoView: self
        )
        isNowPlayingRegistered = true

        // Update metadata immediately after registration
        NowPlayingInfoCenterManager.shared.updateNowPlayingInfo()
    }
    private func cleanupNowPlaying() {
        nowPlayingUpdateTimer?.invalidate()
        nowPlayingUpdateTimer = nil

        // Only remove if we're the currently registered player
        if isNowPlayingRegistered, let player = _player {
            NowPlayingInfoCenterManager.shared.removePlayer(player: player)
            isNowPlayingRegistered = false
        }
    }

    private func updatePictureInPictureSettings() {
        _pip?.setAutomaticEntry(_enterPictureInPictureOnLeave)
        guard !isStartingOrShowingPictureInPicture else { return }

        if _enterPictureInPictureOnLeave {
            initPictureinPicture()
        } else {
            _pip?.deinitPipController()
        }
        setPictureInPictureAllowed(_enterPictureInPictureOnLeave, on: _playerViewController)
    }

    private func setPictureInPictureAllowed(_ allowed: Bool, on controller: AVPlayerViewController?) {
        if #available(iOS 9.0, tvOS 14.0, *) {
            controller?.allowsPictureInPicturePlayback = allowed
        }
        #if os(iOS)
            if #available(iOS 14.2, *) {
                controller?.canStartPictureInPictureAutomaticallyFromInline = allowed
            }
        #endif
    }

    func isPictureInPictureActive() -> Bool {
        #if os(iOS)
            return _playerObserver.isStartingOrShowingPictureInPicture || _pip?._pipController?.isPictureInPictureActive == true
        #else
            return false
        #endif
    }

    @discardableResult
    func initPictureinPicture() -> RCTPictureInPicture? {
        #if os(iOS)
            if _pip == nil { _pip = RCTPictureInPicture(handlers: self) }

            if !_controls && _presentingViewController == nil {
                _pip?.setupPipController(_playerLayer, automaticallyFromInline: _enterPictureInPictureOnLeave)
            }
        #endif
        return _pip
    }

    var pictureInPictureApplicationState: UIApplication.State { UIApplication.shared.applicationState }
    var isLayerPictureInPictureUserExit: Bool { !(_pip?.isProgrammaticExit() ?? false) }

    @objc func _onPictureInPictureExit() {
        handlePictureInPictureExit()
    }

    func handlePictureInPictureWillStart() {
        // IMA may silence the ad itself before PiP didStart is delivered.
        pauseAdIfBlocked()
    }

    func handlePictureInPictureEnter() {
        if isAdPlaybackActive { pauseAdIfBlocked() }
        onPictureInPictureStatusChanged?(["isActive": NSNumber(value: true)])
        
        // A fast exit may finish before the transition animation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.isStartingOrShowingPictureInPicture, UIApplication.shared.applicationState == .active else { return }
            UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
        }
    }

    func handlePictureInPictureExit() {
        finishPictureInPictureExit(wasUserInitiated: isLayerPictureInPictureUserExit)
    }

    func handlePlayerViewControllerPiPExit(returningToApp: Bool) {
        setPictureInPictureAllowed(_enterPictureInPictureOnLeave, on: _playerViewController)
        finishPictureInPictureExit(wasUserInitiated: !returningToApp)
    }

    private func finishPictureInPictureExit(wasUserInitiated: Bool) {
        let appState = pictureInPictureApplicationState
        if wasUserInitiated {
            // An interruption may end before the queued restoration. Let the
            // player's timeControlStatus observer report the stop exactly once.
            pauseFromCommand()
        }
        onPictureInPictureStatusChanged?(["isActive": NSNumber(value: false)])

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.restorePlayerToViews()
            if !wasUserInitiated && appState == .active {
                self.resumePlayer()
            }
        }

        // willEnterForeground can exit PiP while UIKit still reports .background.
        if !wasUserInitiated && _playInBackground && appState == .background {
            resumePlayer()
        }
    }

    func handlePictureInPictureCancellation(wasActive: Bool) {
        if !_playerObserver.isStartingOrShowingPictureInPicture {
            setPictureInPictureAllowed(_enterPictureInPictureOnLeave, on: _playerViewController)
        }
        if wasActive { onPictureInPictureStatusChanged?(["isActive": NSNumber(value: false)]) }
        playPendingAdIfPermitted()
    }

    func handleRestoreUserInterfaceForPictureInPictureStop() {
        if let onRestoreUserInterfaceForPictureInPictureStop {
            onRestoreUserInterfaceForPictureInPictureStop([:])
        } else {
            // The native renderer already has its inline view when JS has no
            // restoration work. AVKit still requires an acknowledgement.
            setRestoreUserInterfaceForPIPStopCompletionHandler(true)
        }
    }

    @objc func setQueue(_ queue: NSArray!) {
        guard let queue = queue as? [NSDictionary], !queue.isEmpty else {
            resetQueue()
            return
        }

        _videoQueue = queue
        _isQueueMode = true

        if _player?.currentItem != nil && _player?.rate ?? 0 > 0 {
            _currentQueueIndex = -1
        }
    }

    private func resetQueue() {
        // Foregrounding clears the queue while a selected replacement may
        // still be loading. Only installation or failure releases its old item.
        _videoQueue = []
        _currentQueueIndex = 0
        _isQueueMode = false
    }

    @objc func handleNextTrack() {
        if _isQueueMode {
            playNextInQueue()
        } else {
            onNextTrack?(["target": reactTag as Any, "nativeHandled": false])
        }
    }

    @objc func handlePreviousTrack() {
        if _isQueueMode {
            playPreviousInQueue()
        } else {
            onPreviousTrack?([
                "target": reactTag as Any, "nativeHandled": false,
            ])
        }
    }

    private func playNextInQueue() {
        guard _isQueueMode else { return }

        _currentQueueIndex += 1

        if _currentQueueIndex >= 0 && _currentQueueIndex < _videoQueue.count {
            let nextSource = _videoQueue[_currentQueueIndex]

            onNextTrack?([
                "target": reactTag as Any,
                "queueIndex": _currentQueueIndex,
                "lectureId": nextSource["id"] as Any,
                "nativeHandled": true,
            ])

            // Don't clear Now Playing info here - wait until new source is ready
            loadQueueSource(nextSource)
        } else {
            endQueue()
        }
    }
    private func playPreviousInQueue() {
        guard _isQueueMode else { return }

        if _currentQueueIndex <= 0 {
            restartCurrentTrack()
            return
        }

        _currentQueueIndex -= 1

        if _currentQueueIndex >= 0 && _currentQueueIndex < _videoQueue.count {
            let previousSource = _videoQueue[_currentQueueIndex]

            onPreviousTrack?([
                "target": reactTag as Any,
                "queueIndex": _currentQueueIndex,
                "lectureId": previousSource["id"] as Any,
                "nativeHandled": true,
            ])

            loadQueueSource(previousSource)
        }
    }

    private func loadQueueSource(_ source: NSDictionary) {
        // The outgoing item stays installed while the next source loads.
        _outgoingQueueItem = _player?.currentItem
        setSrc(source)
    }

    private func restartCurrentTrack() {
        _player?.seek(to: CMTime.zero)
        resumePlayer()
    }

    private func endQueue() {
        cancelPendingResume()
        resetQueue()
        pausePlayer()
    }

    private func configureAudioSession() {
        guard AudioSessionManager.shared.managesAudioSession(for: self), !needsAudioSessionReactivation,
            !AudioSessionManager.shared.shouldDeferActivation else { return }

        let audioSession = AVAudioSession.sharedInstance()

        if audioSession.category == .playback {
            return
        }

        do {
            try audioSession.setCategory(.playback, mode: .default, options: [])

            if !audioSession.isOtherAudioPlaying {
                try audioSession.setActive(true)
            }
        } catch let error as NSError {
            if error.code == -50 {
                attemptAudioSessionReset(audioSession)
            }
        }
    }

    private func attemptAudioSessionReset(_ audioSession: AVAudioSession) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, AudioSessionManager.shared.managesAudioSession(for: self), !self.needsAudioSessionReactivation,
                !AudioSessionManager.shared.shouldDeferActivation else { return }
            do {
                try audioSession.setActive(
                    false,
                    options: .notifyOthersOnDeactivation
                )
                try audioSession.setCategory(.playback)
                try audioSession.setActive(true)
            } catch {
            }
        }
    }

    @objc func applicationWillResignActive(notification _: NSNotification!) {
        if _playerObserver.isStartingOrShowingPictureInPicture { return }
        let isExternalPlaybackActive = getIsExternalPlaybackActive()
        
        // If enterPictureInPictureOnLeave is enabled and video is playing, enter PIP
        if _enterPictureInPictureOnLeave && _isPlaying && !isPictureInPictureActive() {
            enterPictureInPicture()
            return // Don't pause, PIP will handle it
        }
        
        if _playInBackground || _playWhenInactive || !_isPlaying
            || isExternalPlaybackActive
        {
            return
        }

        _rateChangeCandidate = nil
        pausePlayer()
    }

    @objc func applicationDidBecomeActive(notification _: NSNotification!) {
        _returningFromPictureInPicture = false
        // Exit PIP when app comes to foreground
        if isPictureInPictureActive() {
            exitPictureInPicture()
            restorePlayerToViews()
        } else {
            // AVKit may never start a one-off request when the app backgrounds.
            setPictureInPictureAllowed(_enterPictureInPictureOnLeave, on: _playerViewController)
        }
        
        // PiP can finish exiting while UIKit is still inactive. Consume only
        // an ad action already requested before the transition.
        if playPendingAdIfPermitted() { return }

        let isExternalPlaybackActive = getIsExternalPlaybackActive()

        if _playInBackground || _playWhenInactive || !_isPlaying || _paused
            || isExternalPlaybackActive || _audioSessionInterrupted
        {
            return
        }

        resumePlayer()
    }
    @objc func applicationDidEnterBackground(notification _: NSNotification!) {
        _playerObserver.pictureInPictureDidEnterBackground()
        _pip?.pictureInPictureDidEnterBackground()
        // AVKit keeps the player attached throughout its PiP handoff.
        if _playerObserver.isStartingOrShowingPictureInPicture { return }
        handleBackgroundTransition()
    }

    @objc func applicationWillEnterForeground(notification _: NSNotification!) {
        _playerObserver.pictureInPictureWillEnterForeground()
        // UIKit may still report .background while this stop is delivered.
        _returningFromPictureInPicture = isStartingOrShowingPictureInPicture
        // AVKit can ignore stopPictureInPicture() while the app is still backgrounded.
        // Record which transition is underway and issue the stop on activation.
        _pip?.pictureInPictureWillEnterForeground()


        handleForegroundTransition()
    }

    @objc func screenWillLock() {
        if _isQueueMode && _playInBackground && !_paused {
            return
        }

        let isActiveBackgroundPip =
            isPictureInPictureActive()
            && UIApplication.shared.applicationState != .active
        if _playInBackground || !_isPlaying || isActiveBackgroundPip {
            return
        }

        _rateChangeCandidate = nil
        pausePlayer()
    }

    @objc func screenDidUnlock() {
        if _isQueueMode && _playInBackground && !_paused {
            return
        }

        let isActiveBackgroundPip =
            isPictureInPictureActive()
            && UIApplication.shared.applicationState != .active
        if _paused || isActiveBackgroundPip { return }

        resumePlayer()
    }

    private func handleBackgroundTransition() {
        if !_paused && isPictureInPictureActive() {
            resumePlayer()
        }

        let isExternalPlaybackActive = getIsExternalPlaybackActive()
        if !_playInBackground || isExternalPlaybackActive
            || isPictureInPictureActive()
        {
            return
        }
        configureAudioSession()
        scheduleNowPlayingUpdate()
        // Needed to play sound in background. See https://developer.apple.com/library/ios/qa/qa1668/_index.html
        clearPlayerFromViews()
    }

    private func handleForegroundTransition() {
        if _isQueueMode && _playInBackground && !_audioSessionInterrupted {
            configureAudioSession()
            resumePlayer()
            scheduleNowPlayingUpdate()
        }

        applyModifiers()
        restorePlayerToViews()
        scheduleNowPlayingUpdate()
    }

    private func getIsExternalPlaybackActive() -> Bool {
        #if os(visionOS)
            return false
        #else
            return _player?.isExternalPlaybackActive ?? false
        #endif
    }

    private func pausePlayer() {
        _player?.pause()
        _player?.rate = 0.0
    }

    // A host-managed session may already be active while the shared manager
    // still remembers the interruption. This view tracks its own resume permission.
    private var shouldDeferManagedActivation: Bool {
        AudioSessionManager.shared.managesAudioSession(for: self) && AudioSessionManager.shared.shouldDeferActivation
    }

    private var needsAudioSessionReactivation: Bool {
        _audioSessionInterrupted || _interruptedBeforeFirstItem || _playbackAwaitingSessionActivation
            || (_itemNeedingReactivation != nil && _itemNeedingReactivation === _player?.currentItem)
    }

    private var isPostroll: Bool {
        if case .postroll = _adContent { return true }
        return false
    }

    private var canContinuePlayback: Bool { !_paused && !isPostroll && playbackPermitted }

    private var playbackPermitted: Bool {
        !_explicitlyPaused && !_playbackHeldForLoading && !needsAudioSessionReactivation
            && !_playerObserver.isClosingPictureInPicture && _pip?.isClosingPictureInPicture != true
            && (_outgoingQueueItem == nil || _outgoingQueueItem !== _player?.currentItem)
    }

    private func resumePlayer() {
        guard !playPendingAdIfPermitted(), !_adPlaying, canContinuePlayback else { return }
        // Use atomic API to resume at correct rate
        if #available(iOS 10.0, *), _rate != 1.0 {
            _player?.playImmediately(atRate: _rate)
        } else {
            _player?.play()
            if _rate != 1.0 {
                _player?.rate = _rate
            }
        }
    }

    private func clearPlayerFromViews() {
        _playerLayer?.player = nil
        _playerViewController?.player = nil
    }

    private func restorePlayerToViews() {
        _playerLayer?.player = _player
        _playerObserver.restorePlayerViewController()
    }

    @objc func audioRouteChanged(notification: NSNotification!) {
        if let userInfo = notification.userInfo,
            let value = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
            AVAudioSession.RouteChangeReason(rawValue: value) == .oldDeviceUnavailable
        {
            _rateChangeCandidate = nil
            onVideoAudioBecomingNoisy?(["target": reactTag as Any])
        }
    }

    @objc func audioSessionInterruption(notification: NSNotification) {
        guard let userInfo = notification.userInfo,
            let typeValue = userInfo[AVAudioSessionInterruptionTypeKey]
                as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: typeValue)
        else {
            return
        }

        switch type {
        case .began:
            handleInterruptionBegan()
        case .ended:
            let options = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            handleInterruptionEnded(options: .init(rawValue: options))
        @unknown default:
            break
        }
    }

    // timeControlStatus drives UI events, but doesn't say why playback stopped.
    // The system's rate change can arrive on either side of .began.
    @available(iOS 15.0, tvOS 15.0, *)
    @objc func playerRateDidChange(notification: NSNotification) {
        guard let player = notification.object as? AVPlayer, player === _player,
            player.rate == 0, !_explicitlyPaused,
            let item = _rateChangeCandidate, item === player.currentItem,
            let reason = notification.userInfo?[AVPlayer.rateDidChangeReasonKey]
        else { return }

        let interrupted = AVPlayer.RateDidChangeReason.audioSessionInterrupted
        guard reason as? AVPlayer.RateDidChangeReason == interrupted
            || reason as? String == interrupted.rawValue else { return }

        _rateChangeCandidate = nil
        _itemNeedingReactivation = item
        _interruptedItem = item
        _paused = true
    }

    var reportsInterruptionRateReason: Bool {
        if #available(iOS 15.0, tvOS 15.0, *) { return true }
        return false
    }

    private var canPauseThroughNativeControls: Bool {
        _controls || _playerViewController != nil || isPictureInPictureActive() || getIsExternalPlaybackActive()
    }

    private func handleInterruptionBegan() {
        guard !_audioSessionInterrupted else { return }
        guard let player = _player, let item = player.currentItem else {
            // onLoadStart can precede the first AVPlayerItem. Preserve the same
            // interruption permission across installation and the restoration seek.
            if isSetSourceOngoing && !_paused && !_explicitlyPaused && !_interruptedBeforeFirstItem {
                _audioSessionInterrupted = true
                _interruptedBeforeFirstItem = true
                _paused = true
                reportPendingPlayStopped()
            }
            return
        }
        _audioSessionInterrupted = true

        // Before rate-change reasons were available, a zero rate was ambiguous
        // when AVKit owned transport. Only use prior play intent on app-controlled
        // surfaces, where Pause commands explicitly cancel the candidate.
        let legacySystemStop = !reportsInterruptionRateReason && !canPauseThroughNativeControls
            && _rateChangeCandidate === item
        // Initial Play can still be waiting for the restoration seek after readiness.
        let awaitingInitialPlay = !_paused && _lastPausedItem !== item
            && (item === _itemAwaitingInitialModifiers || _playbackHeldForLoading)
        let contentHeld = (_playbackHeldForLoading && !_paused) || _adContent?.item === item
        guard !_explicitlyPaused, _itemNeedingReactivation !== item,
            awaitingInitialPlay || contentHeld || legacySystemStop || (!_paused && player.rate != 0)
        else { return }

        _paused = true
        _rateChangeCandidate = nil
        _itemNeedingReactivation = item
        _interruptedItem = item
        if _adPlaying { setAdPlaybackPaused(true) }
        if player.rate != 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            pausePlayer()
        } else if awaitingInitialPlay && !_adPlaying && _adContent == nil {
            reportPendingPlayStopped()
        }
    }

    private func reportPendingPlayStopped() {
        // A pending Play can be cancelled before AVPlayer ever leaves .paused.
        // The UI still needs the stop, even during restoration of the initial seek.
        _isPlaying = false
        _lastPausedItem = _player?.currentItem
        onVideoPlaybackStateChanged?([
            "isPlaying": false, "isSeeking": false, "target": reactTag as Any,
        ])
    }

    private func handleInterruptionEnded(options: AVAudioSession.InterruptionOptions) {
        guard _audioSessionInterrupted else { return }
        _audioSessionInterrupted = false
        _rateChangeCandidate = nil
        if _interruptedBeforeFirstItem {
            if options.contains(.shouldResume), !_explicitlyPaused, reactivateAudioSession() {
                _interruptedBeforeFirstItem = false
                _playbackAwaitingSessionActivation = false
                _paused = false
            }
            return
        }
        let item = _interruptedItem
        _interruptedItem = nil

        guard options.contains(.shouldResume), let item,
            item === _player?.currentItem, _player?.rate == 0, _rate != 0
        else { return }

        guard reactivateAudioSession() else { return }
        _playbackAwaitingSessionActivation = false
        _itemNeedingReactivation = nil
        scheduleNowPlayingUpdate()
        if _adPlaying {
            requestAdResume()
        } else if isPostroll {
            playPendingAdIfPermitted()
        } else {
            _paused = false
            // A newly installed item applies its selected rate when it becomes ready.
            if item !== _itemAwaitingInitialModifiers { resumePlayer() }
        }
    }

    func reactivateAudioSession() -> Bool {
        !AudioSessionManager.shared.managesAudioSession(for: self) || AudioSessionManager.shared.activateAudioSession(force: true)
    }

    private func stopWhileSessionActivationIsUnavailable() {
        // Another view can clear the manager's deferral before this item loads.
        // Keep this view stopped until a successful Play or permitted system resume.
        _playbackAwaitingSessionActivation = true
        _paused = true
        reportPendingPlayStopped()
    }

    // A session interruption may never send .ended. Only a Play command
    // may attempt recovery early, never a prop refresh or foreground event.
    @discardableResult
    func resumeFromCommand() -> Bool {
        if needsAudioSessionReactivation || shouldDeferManagedActivation {
            guard reactivateAudioSession() else {
                stopWhileSessionActivationIsUnavailable()
                return false
            }
            _audioSessionInterrupted = false
            _interruptedBeforeFirstItem = false
            _playbackAwaitingSessionActivation = false
            _itemNeedingReactivation = nil
            _interruptedItem = nil
            _rateChangeCandidate = nil
        }
        // An explicit Play is a new attempt even if loading already reported a
        // stopped item. A later Pause or toggle can cancel it before release.
        if _paused || hasPendingContentStart { _lastPausedItem = nil }
        _explicitlyPaused = false
        if _adPlaying, _adContent == nil, let item = _player?.currentItem {
            // Play may arrive after a Pause between ad start and IMA's content hold.
            _adContent = .resumeAfterBreak(item)
        } else if case .postroll(_, loaded: false) = _adContent, !_adPlaying {
            // An explicit replay after natural completion starts the content again.
            _adContent = nil
        }
        applyPaused(false)
        AudioSessionManager.shared.playerPropertiesChanged(view: self)
        return true
    }

    @discardableResult
    func cancelInterruptionResume() -> Bool {
        // Remote Pause may arrive before the first .playing observation.
        let wasWaitingForLoad = (_playbackHeldForLoading || _outgoingQueueItem != nil) && !_paused
        _explicitlyPaused = true
        if case .resume = _pendingAdPlayback { _pendingAdPlayback = nil }
        return cancelPendingResume() || wasWaitingForLoad
    }

    // A finished item must not impose an explicit Pause on its replacement.
    @discardableResult
    private func cancelPendingResume() -> Bool {
        _paused = true
        _rateChangeCandidate = nil
        guard _interruptedItem != nil else { return false }
        _interruptedItem = nil
        return true
    }

    @objc func handleRotation() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            self.setNeedsLayout()
            self.layoutIfNeeded()

            if let playerViewController = self._playerViewController {
                self.updatePlayerViewControllerFrame(playerViewController)
            }
        }
    }

    private func updatePlayerViewControllerFrame(
        _ playerViewController: RCTVideoPlayerViewController
    ) {
        let bounds = UIScreen.main.bounds
        playerViewController.view.frame = bounds
        playerViewController.view.setNeedsLayout()
        playerViewController.view.layoutIfNeeded()

        playerViewController.contentOverlayView?.frame = bounds
        for subview in playerViewController.contentOverlayView?.subviews ?? [] {
            subview.frame = bounds
        }
    }

    func applyNextSource() {
        if let nextSource = nextSource {
            isSetSourceOngoing = false
            let nextSrc = nextSource
            self.nextSource = nil
            setSrc(nextSrc)
        }
    }

    @objc func setSrc(_ source: NSDictionary!) {
        if isSetSourceOngoing || nextSource != nil {
            handlePendingSource(source)
            return
        }

        isSetSourceOngoing = true
        initializeSource(source)

    }

    private func handlePendingSource(_ source: NSDictionary!) {
        if !_isQueueMode {
            _player?.replaceCurrentItem(with: nil)
        }
        nextSource = source
    }

    private func initializeSource(_ source: NSDictionary!) {
        // Retiring a renderer can complete an outstanding AVKit UI restoration.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            self._source = VideoSource(source)

            guard let sourceUri = self._source?.uri, !sourceUri.isEmpty else {
                self.handleEmptySource()
                return
            }

            // A queued replacement keeps the AVPlayer and its remote-command
            // target. A Pause received while the item loads still belongs here.
            if self._showNotificationControls && self._outgoingQueueItem == nil {
                self.cleanupNowPlaying()
            }

            if !self._isQueueMode {
                self.removePlayerLayer()
                self._playerObserver.player = nil
                self._drmManager = nil
                self._playerObserver.playerItem = nil
            }

            RCTVideoUtils.delay { [weak self] in
                await self?.prepareAndSetupPlayer()
            }

            self._videoLoadStarted = true
            self.applyNextSource()
        }
    }

    private func handleEmptySource() {
        _player?.replaceCurrentItem(with: nil)
        isSetSourceOngoing = false
        applyNextSource()

        cleanupNowPlaying()
    }

    private func prepareAndSetupPlayer() {
        Task { [weak self] in
            guard let self = self else { return }

            do {
                let playerItem = try await self.preparePlayerItem()
                try await self.setupPlayer(playerItem: playerItem)
            } catch {
                self.handlePlayerSetupError(error)
            }
        }
    }

    private func handlePlayerSetupError(_ error: Error) {
        _outgoingQueueItem = nil
        onVideoError?(["error": error.localizedDescription])
        isSetSourceOngoing = false
        applyNextSource()

        cleanupNowPlaying()
    }

    func preparePlayerItem() async throws -> AVPlayerItem {
        guard let source = _source else {
            isSetSourceOngoing = false
            applyNextSource()
            throw NSError(domain: "", code: 0, userInfo: nil)
        }

        dispatchLoadStartEvent()

        if let uri = source.uri, uri.starts(with: "ph://") {
            return try await preparePHAssetPlayerItem(uri: uri, source: source)
        }

        return try await prepareRegularPlayerItem(source: source)
    }

    private func dispatchLoadStartEvent() {
        onVideoLoadStart?([
            "src": [
                "uri": _source?.uri ?? NSNull() as Any,
                "type": _source?.type ?? NSNull(),
                "isNetwork": NSNumber(value: _source?.isNetwork ?? false),
            ],
            "drm": _source?.drm.json ?? NSNull(),
            "target": reactTag as Any,
        ])
    }

    private func preparePHAssetPlayerItem(uri: String, source: VideoSource)
        async throws -> AVPlayerItem
    {
        guard let photoAsset = await RCTVideoUtils.preparePHAsset(uri: uri)
        else {
            throw NSError(domain: "", code: 0, userInfo: nil)
        }

        if let overridePlayerAsset = await ReactNativeVideoManager.shared
            .overridePlayerAsset(source: source, asset: photoAsset)
        {
            if overridePlayerAsset.type == .full {
                return AVPlayerItem(asset: overridePlayerAsset.asset)
            }
            return await playerItemPrepareText(
                source: source,
                asset: overridePlayerAsset.asset,
                assetOptions: nil,
                uri: source.uri ?? ""
            )
        }

        return await playerItemPrepareText(
            source: source,
            asset: photoAsset,
            assetOptions: nil,
            uri: source.uri ?? ""
        )
    }

    private func prepareRegularPlayerItem(source: VideoSource) async throws
        -> AVPlayerItem
    {
        guard let assetResult = RCTVideoUtils.prepareAsset(source: source),
            let asset = assetResult.asset,
            let assetOptions = assetResult.assetOptions
        else {
            isSetSourceOngoing = false
            applyNextSource()
            throw NSError(domain: "", code: 0, userInfo: nil)
        }

        if let startPosition = _source?.startPosition {
            _startPosition = startPosition / 1000
        }

        #if USE_VIDEO_CACHING
            if _videoCache.shouldCache(source: source) {
                return try await _videoCache.playerItemForSourceUsingCache(
                    source: source,
                    assetOptions: assetOptions
                )
            }
        #endif

        if source.drm.json != nil {
            setupDRM(asset: asset, source: source)
        }

        if let overridePlayerAsset = await ReactNativeVideoManager.shared
            .overridePlayerAsset(source: source, asset: asset)
        {
            if overridePlayerAsset.type == .full {
                return AVPlayerItem(asset: overridePlayerAsset.asset)
            }
            return await playerItemPrepareText(
                source: source,
                asset: overridePlayerAsset.asset,
                assetOptions: assetOptions,
                uri: source.uri ?? ""
            )
        }

        return await playerItemPrepareText(
            source: source,
            asset: asset,
            assetOptions: assetOptions,
            uri: source.uri ?? ""
        )
    }

    private func setupDRM(asset: AVAsset, source: VideoSource) {
        if _drmManager == nil {
            _drmManager = ReactNativeVideoManager.shared.getDRMManager()
        }

        _drmManager?.createContentKeyRequest(
            asset: asset as! AVContentKeyRecipient,
            drmParams: source.drm,
            reactTag: reactTag,
            onVideoError: onVideoError,
            onGetLicense: onGetLicense
        )
    }

    func setupPlayer(playerItem: AVPlayerItem) async throws {
        guard isSetSourceOngoing else { return }

        if _player?.currentItem !== playerItem {
            #if USE_GOOGLE_IMA
                _imaAdsManager?.releaseAds()
                _imaAdsManager = nil
                _didRequestAds = false
            #endif
            if let adContent = _adContent?.item {
                if _itemNeedingReactivation === adContent {
                    _itemNeedingReactivation = playerItem
                    if _interruptedItem === adContent { _interruptedItem = playerItem }
                } else if !_explicitlyPaused && !needsAudioSessionReactivation && !shouldDeferManagedActivation {
                    _paused = false
                }
            }
            _pendingAdPlayback = nil
            _adLinkOpener = nil
            _adContent = nil
            _adPlaying = false
        }
        if _interruptedBeforeFirstItem {
            _interruptedBeforeFirstItem = false
            _itemNeedingReactivation = playerItem
            if _audioSessionInterrupted && !_explicitlyPaused { _interruptedItem = playerItem }
        }
        configurePlayerItem(playerItem)

        if _player == nil {
            createNewPlayer(with: playerItem)
        } else {
            updateExistingPlayer(with: playerItem)
        }

        finalizePlayerSetup()
    }

    private func configurePlayerItem(_ playerItem: AVPlayerItem) {
        _itemAwaitingInitialModifiers = playerItem
        _playerItem = playerItem
        _playerObserver.playerItem = _playerItem
        setPreferredForwardBufferDuration(_preferredForwardBufferDuration)
        setPlaybackRange(
            playerItem,
            withCropStart: _source?.cropStart,
            withCropEnd: _source?.cropEnd
        )
        setFilter(_filterName)

        if let maxBitRate = _maxBitRate {
            _playerItem?.preferredPeakBitRate = Double(maxBitRate)
        }
    }

    private func createNewPlayer(with playerItem: AVPlayerItem) {
        _player = AVPlayer()
        ReactNativeVideoManager.shared.onInstanceCreated(
            id: instanceId,
            player: _player as Any
        )
        _player!.replaceCurrentItem(with: playerItem)

        addUnwantedResumeObservers()

        if _showNotificationControls {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, let player = self._player else { return }

                // Only update if player item is ready
                if player.currentItem?.status == .readyToPlay {
                    NowPlayingInfoCenterManager.shared.registerPlayer(
                        player: player,
                        videoView: self
                    )
                    self.isNowPlayingRegistered = true
                    NowPlayingInfoCenterManager.shared.updateNowPlayingInfo()
                }
            }
        }
    }

    private func updateExistingPlayer(with playerItem: AVPlayerItem) {
        // A permitted end may arrive on either side of a queue replacement.
        if let outgoing = _outgoingQueueItem, outgoing === _interruptedItem,
            outgoing === _player?.currentItem, _audioSessionInterrupted {
            _interruptedItem = playerItem
            _itemNeedingReactivation = playerItem
        }
        _player?.replaceCurrentItem(with: playerItem)
        _outgoingQueueItem = nil

        if _showNotificationControls {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, let player = self._player else { return }
                NowPlayingInfoCenterManager.shared.registerPlayer(
                    player: player,
                    videoView: self
                )
                self.isNowPlayingRegistered = true
                NowPlayingInfoCenterManager.shared.updateNowPlayingInfo()
            }
        }

        // Next and Previous continue here when the replacement is installed.
        // A timer could restart the old item after a Pause or queue clear.
        if _isQueueMode && _playInBackground {
            resumePlayer()
        }
    }

    private func addUnwantedResumeObservers() {
        guard let player = _player else { return }
        // Token-based so repeated calls replace rather than stack, and the observation is
        // removed when this view deallocates. A leftover addObserver(self, ...) registration
        // crashes on older iOS (reproduced on 17) once the AVPlayer outlives the view:
        // EXC_BAD_ACCESS in KVO_IS_RETAINING_ALL_OBSERVERS_OF_THIS_OBJECT_IF_IT_CRASHES_...
        _playerRateObserver = player.observe(\.rate, options: [.new, .old]) {
            [weak self] _, change in
            guard let newRate = change.newValue, let oldRate = change.oldValue
            else { return }
            self?.handleUnwantedRateChange(newRate: newRate, oldRate: oldRate)
        }
    }

    private var _playerRateObserver: NSKeyValueObservation?

    private func handleUnwantedRateChange(newRate: Float, oldRate: Float) {
        // This observer watches for unwanted rate changes (e.g., from AVPlayerViewController controls in PiP)
        // If the player resumed at the wrong rate (e.g., 1.0 when we want 1.5x), correct it immediately
        if newRate > 0 && oldRate == 0 {
            // Player just resumed from pause
            if newRate != _rate && _rate != 0 {
                // Wrong rate was applied, correct it immediately
                if #available(iOS 10.0, *) {
                    _player?.playImmediately(atRate: _rate)
                } else {
                    _player?.rate = _rate
                }
            }
        }

        // Only update our internal rate if it actually changed to what we expect
        // Don't let external controls (like PiP buttons) override our desired rate
        if newRate > 0 && abs(newRate - _rate) < 0.01 {
            // Rate is correct, send the event to JavaScript
            onPlaybackRateChange?([
                "playbackRate": NSNumber(value: newRate),
                "target": reactTag as Any,
            ])
        }
    }
    private func finalizePlayerSetup() {
        _playerObserver.player = _player
        applyModifiers()
        _player?.actionAtItemEnd = .none

        if #available(iOS 10.0, *) {
            setAutomaticallyWaitsToMinimizeStalling(
                _automaticallyWaitsToMinimizeStalling
            )
        }

        #if USE_GOOGLE_IMA
            if _source?.adParams.adTagUrl != nil {
                _contentPlayhead = IMAAVPlayerContentPlayhead(
                    avPlayer: _player!
                )
                _imaAdsManager = RCTIMAAdsManager(video: self)
                _imaAdsManager?.setUpAdsLoader()
            }
        #endif

        isSetSourceOngoing = false
        applyNextSource()
    }

    func playerItemPrepareText(
        source: VideoSource,
        asset: AVAsset!,
        assetOptions: NSDictionary?,
        uri: String
    ) async -> AVPlayerItem {
        let playerItem: AVPlayerItem

        if source.textTracks.isEmpty == true || uri.hasSuffix(".m3u8") {
            playerItem = AVPlayerItem(asset: asset)
        } else {
            _allowsExternalPlayback = false
            let mixComposition = await RCTVideoUtils.generateMixComposition(
                asset
            )
            let validTextTracks = await RCTVideoUtils.getValidTextTracks(
                asset: asset,
                assetOptions: assetOptions,
                mixComposition: mixComposition,
                textTracks: source.textTracks
            )

            if validTextTracks.count != source.textTracks.count {
                setSelectedTextTrack(_selectedTextTrackCriteria)
            }

            playerItem = AVPlayerItem(asset: mixComposition)
        }

        return await playerItemPropagateMetadata(playerItem)
    }

    func playerItemPropagateMetadata(_ playerItem: AVPlayerItem!) async
        -> AVPlayerItem
    {
        var mapping: [AVMetadataIdentifier: Any] = [:]

        if let customMetadata = _source?.customMetadata {
            if let title = customMetadata.title {
                mapping[.commonIdentifierTitle] = title
            }
            if let artist = customMetadata.artist {
                mapping[.commonIdentifierArtist] = artist
            }
            if let subtitle = customMetadata.subtitle {
                mapping[.iTunesMetadataTrackSubTitle] = subtitle
            }
            if let description = customMetadata.description {
                mapping[.commonIdentifierDescription] = description
            }
            if let autoplay = customMetadata.autoPlay {
                mapping[.commonIdentifierDescription] = autoplay
            }
            if let imageUri = customMetadata.imageUri,
                let imageData = await RCTVideoUtils.createImageMetadataItem(
                    imageUri: imageUri
                )
            {
                mapping[.commonIdentifierArtwork] = imageData
            }
        }

        if #available(iOS 12.2, *), !mapping.isEmpty {
            playerItem.externalMetadata = RCTVideoUtils.createMetadataItems(
                for: mapping
            )
        }

        #if os(tvOS)
            if let chapters = _chapters {
                playerItem.navigationMarkerGroups =
                    RCTVideoTVUtils.makeNavigationMarkerGroups(chapters)
            }
        #endif

        return playerItem
    }

    func sendProgressUpdate(didEnd: Bool = false) {
        #if !USE_GOOGLE_IMA
            guard onVideoProgress != nil else { return }
        #endif

        guard let video = _player?.currentItem, video.status == .readyToPlay
        else { return }

        let playerDuration = RCTVideoUtils.playerItemDuration(_player)
        guard !CMTIME_IS_INVALID(playerDuration) else { return }

        var currentTime = _player?.currentTime()
        if currentTime != nil && _source?.cropStart != nil {
            currentTime = CMTimeSubtract(
                currentTime!,
                CMTimeMake(value: _source?.cropStart ?? 0, timescale: 1000)
            )
        }

        let currentPlaybackTime = _player?.currentItem?.currentDate()
        let duration = CMTimeGetSeconds(playerDuration)
        var currentTimeSecs = CMTimeGetSeconds(currentTime ?? .zero)

        if currentTimeSecs > duration || didEnd {
            currentTimeSecs = duration
        }

        guard currentTimeSecs >= 0 else { return }

        #if USE_GOOGLE_IMA
            if !_didRequestAds && currentTimeSecs >= 0.0001
                && _source?.adParams.adTagUrl != nil
            {
                _imaAdsManager?.requestAds()
                _didRequestAds = true
            }
        #endif

        onVideoProgress?([
            "currentTime": currentTimeSecs,
            "playableDuration": RCTVideoUtils.calculatePlayableDuration(
                _player,
                withSource: _source
            ),
            "atValue": currentTime?.value ?? .zero,
            "currentPlaybackTime": NSNumber(
                value: Double(
                    currentPlaybackTime?.timeIntervalSince1970 ?? 0 * 1000
                )
            ).int64Value,
            "target": reactTag as Any,
            "seekableDuration": RCTVideoUtils.calculateSeekableDuration(
                _player
            ),
        ])
    }

    @objc func setPlaybackIntent(_ intent: NSDictionary?) {
        guard let paused = intent?["paused"] as? Bool,
            let isCommand = intent?["isCommand"] as? Bool,
            let commandId = (intent?["commandId"] as? NSNumber)?.doubleValue,
            commandId.isFinite, commandId > _lastPlaybackCommandId
        else { return }

        // Re-selecting a class can deliver a new playback policy without a
        // matching imperative command, even when the AVPlayerItem is unchanged.
        if isCommand || intent?["isRestoration"] as? Bool != true {
            applyPlaybackIntent(paused, commandId: commandId)
            return
        }

        // A replacement view restores previously delivered intent. Consume its
        // ID before a delayed command arrives and preserve any native stop.
        _lastPlaybackCommandId = commandId
        if paused {
            setPaused(true)
        } else if needsAudioSessionReactivation || shouldDeferManagedActivation {
            if !_paused { stopWhileSessionActivationIsUnavailable() }
        } else if !_paused, _player?.rate == 0 {
            handleResume()
        }
    }

    func applyPlaybackIntent(_ paused: Bool, commandId: Double) {
        // The imperative call and its prop can arrive in either order. Consume
        // the request before issuing transport, including on activation failure.
        guard commandId.isFinite, commandId > _lastPlaybackCommandId else { return }
        _lastPlaybackCommandId = commandId
        _pausedByProp = paused
        if paused {
            pauseFromCommand()
        } else {
            resumeFromCommand()
        }
    }

    @objc func setPaused(_ paused: Bool) {
        if paused {
            _pausedByProp = true
            pauseFromCommand(reportPendingPlay: false)
            return
        }

        // A prop refresh must not undo a native Pause or a denied interruption.
        // A true → false transition can retry activation, even without .ended.
        let observedStop = _lastPausedItem != nil && _lastPausedItem === _player?.currentItem
        let wasPausedByProp = _pausedByProp
        _pausedByProp = false
        guard wasPausedByProp || (!needsAudioSessionReactivation && !_explicitlyPaused && !observedStop)
        else { return }
        if wasPausedByProp, !_paused, _player?.rate ?? 0 > 0 { return }
        resumeFromCommand()
    }

    // Loading and restoring a seek may temporarily hold a playing item. Lifting
    // this hold can continue existing intent but cannot request session recovery.
    @objc func setPlaybackHeldForLoading(_ held: Bool) {
        guard _playbackHeldForLoading != held else { return }
        _playbackHeldForLoading = held
        if held {
            if _adPlaying && isAdPlaybackActive {
                setAdPlaybackPaused(true)
                requestAdResume()
            }
            if let player = _player, player.rate != 0 {
                _itemPausedForLoading = player.currentItem
                pausePlayer()
            }
        } else {
            _itemPausedForLoading = nil
            if _player?.rate == 0 { resumePlayer() }
        }
    }

    var isPlayingForRemoteCommands: Bool {
        if _adPlaying { return isAdPlaybackActive }
        return (_player?.rate ?? 0) != 0
    }

    var shouldPauseOnRemoteToggle: Bool {
        if _adPlaying, case .resume = _pendingAdPlayback, !_explicitlyPaused,
            !needsAudioSessionReactivation, !shouldDeferManagedActivation {
            return true
        }
        return isPlayingForRemoteCommands || hasUnreportedPendingPlay
    }

    var isAdPlaybackActive: Bool {
        #if USE_GOOGLE_IMA
            return _imaAdsManager?.getAdsManager()?.adPlaybackInfo.isPlaying == true
        #else
            return false
        #endif
    }

    private var hasPendingContentStart: Bool {
        guard !_paused, !_explicitlyPaused, !_adPlaying, _adContent == nil else { return false }
        guard let player = _player, let item = player.currentItem else { return isSetSourceOngoing }
        return player.rate == 0 && player.timeControlStatus == .paused
            && (_playbackHeldForLoading || item === _itemAwaitingInitialModifiers || item === _outgoingQueueItem)
    }

    private var hasUnreportedPendingPlay: Bool {
        hasPendingContentStart && (_lastPausedItem == nil || _lastPausedItem !== _player?.currentItem)
    }

    @discardableResult
    func pauseFromCommand(reportPendingPlay: Bool = true) -> Bool {
        let wasPlaying = isPlayingForRemoteCommands || (_adPlaying && !_explicitlyPaused)
        let stoppedPendingPlay = hasUnreportedPendingPlay
        let cancelled = cancelInterruptionResume()
        applyPaused(true)
        if reportPendingPlay, stoppedPendingPlay,
            _lastPausedItem == nil || _lastPausedItem !== _player?.currentItem {
            reportPendingPlayStopped()
        }
        AudioSessionManager.shared.playerPropertiesChanged(view: self)
        return wasPlaying || cancelled || stoppedPendingPlay
    }

    private func applyPaused(_ paused: Bool) {
        _paused = paused
        if paused {
            handlePause()
        } else {
            handleResume()
        }
    }

    func setAdPlaybackPaused(_ paused: Bool) {
        #if USE_GOOGLE_IMA
            guard let manager = _imaAdsManager?.getAdsManager() else { return }
            if paused { manager.pause() } else { manager.resume() }
        #endif
    }

    private func handlePause() {
        if _adPlaying {
            setAdPlaybackPaused(true)
        } else {
            pausePlayer()
        }
    }

    private func handleResume() {
        if _adPlaying {
            requestAdResume()
            return
        }
        if playPendingAdIfPermitted() { return }
        guard canContinuePlayback else { return }
        if _player?.rate == 0 {
            configureAudioSession()
        }

        if #available(iOS 10.0, *), !_automaticallyWaitsToMinimizeStalling {
            _player?.playImmediately(atRate: _rate)
        } else {
            resumePlayer()
        }

        if let player = _player, _rate != 1 {
            scheduleRateCorrection(for: player, after: 0.25)
        }
    }

    private func correctPlaybackRate(for player: AVPlayer) {
        guard player === _player, canContinuePlayback, player.rate > 0,
            player.rate != _rate else { return }
        player.rate = _rate
    }

    private func scheduleRateCorrection(for player: AVPlayer, after delay: TimeInterval) {
        guard let item = player.currentItem else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak player, weak item] in
            guard let player, let item, player.currentItem === item else { return }
            self?.correctPlaybackRate(for: player)
        }
    }

    @objc func setSeek(_ time: NSNumber, _ tolerance: NSNumber) {
        guard let item = _player?.currentItem, let player = _player,
            item.status == .readyToPlay
        else {
            _pendingSeekTime = time.floatValue
            _pendingSeek = true
            return
        }

        _pendingSeek = true

        RCTPlayerOperations.seek(
            player: player,
            playerItem: item,
            seekTime: time.floatValue,
            seekTolerance: tolerance.floatValue
        ) { [weak self, weak player] finished in
            guard let self, let player, player === self._player, player.currentItem === item else { return }

            self._playerObserver.addTimeObserverIfNotSet()
            if finished && self.canContinuePlayback && player.rate > 0 {
                self.correctPlaybackRate(for: player)
                if self._rate != 1 {
                    self.scheduleRateCorrection(for: player, after: 0.3)
                }
            }

            self.onVideoSeek?([
                "currentTime": NSNumber(
                    value: Float(CMTimeGetSeconds(item.currentTime()))
                ),
                "seekTime": time,
                "target": self.reactTag as Any,
            ])
        }

        _pendingSeek = false
    }

    @objc func setRate(_ rate: Float) {
        _rate = rate
        // Always apply rate if player is playing (not paused)
        // This ensures rate changes are applied even during playback
        if _player?.rate != 0 {
            _player?.rate = rate
        }
        // Note: If paused, rate will be applied by resumePlayer() when playback resumes
    }

    @objc func setMuted(_ muted: Bool) {
        _muted = muted
        applyModifiers()
    }

    @objc func setVolume(_ volume: Float) {
        _volume = volume
        applyModifiers()
    }

    @objc func setAudioOutput(_ audioOutput: String) {
        _audioOutput = audioOutput
        AudioSessionManager.shared.playerPropertiesChanged(view: self)
    }

    func applyModifiers() {
        guard let video = _player?.currentItem, video.status == .readyToPlay
        else { return }

        configureMuteAndVolume()
        configureDisplaySleep()
        configureExternalPlayback()

        if let maxBitRate = _maxBitRate {
            setMaxBitRate(maxBitRate)
        }

        applyTrackSelections()
        applyUISettings()
        if _itemAwaitingInitialModifiers === video { _itemAwaitingInitialModifiers = nil }

        AudioSessionManager.shared.playerPropertiesChanged(view: self)
    }

    private func configureMuteAndVolume() {
        if _muted {
            if !_controls {
                _player?.volume = 0
            }
            _player?.isMuted = true
        } else {
            _player?.volume = _volume
            _player?.isMuted = false
        }
    }

    private func configureDisplaySleep() {
        if #available(iOS 12.0, tvOS 12.0, *) {
            #if !os(visionOS)
                _player?.preventsDisplaySleepDuringVideoPlayback =
                    _preventsDisplaySleepDuringVideoPlayback
            #endif
        }
    }

    private func configureExternalPlayback() {
        #if !os(visionOS)
            _player?.allowsExternalPlayback = _allowsExternalPlayback
        #endif
    }

    private func applyTrackSelections() {
        setSelectedTextTrack(_selectedTextTrackCriteria)
        setSelectedAudioTrack(_selectedAudioTrackCriteria)
    }

    private func applyUISettings() {
        setResizeMode(_resizeMode)
        setRepeat(_repeat)
        setControls(_controls)
        // Reapplying modifiers is not a pause command.
        if !_adPlaying && !needsAudioSessionReactivation {
            applyPaused(_paused)
        }
        setAllowsExternalPlayback(_allowsExternalPlayback)
    }

    @objc func setResizeMode(_ mode: String) {
        let resizeMode: AVLayerVideoGravity = {
            switch mode {
            case "contain", "none": return .resizeAspect
            case "cover": return .resizeAspectFill
            case "stretch": return .resize
            default: return .resizeAspect
            }
        }()

        if _controls {
            _playerViewController?.videoGravity = resizeMode
        } else {
            _playerLayer?.videoGravity = resizeMode
        }

        _resizeMode = mode
    }

    @objc func setControls(_ controls: Bool) {
        guard
            _controls != controls
                || (_playerLayer == nil && _playerViewController == nil)
        else { return }

        _controls = controls

        if _controls {
            removePlayerLayer()
            usePlayerViewController()
        } else {
            removePlayerViewController()
            usePlayerLayer()
        }
    }

    private func removePlayerViewController() {
        let controller = _playerViewController
        controller?.view.removeFromSuperview()
        controller?.removeFromParent()
        _playerViewController = nil
        _playerObserver.playerViewController = nil
        setPictureInPictureAllowed(false, on: controller)
    }

    @objc func setShowNotificationControls(_ showNotificationControls: Bool) {
        _showNotificationControls = showNotificationControls
        scheduleNowPlayingUpdate()
    }

    func usePlayerViewController() {
        guard let _player, let _playerItem else { return }

        if _playerViewController == nil {
            _playerViewController = createPlayerViewController(
                player: _player,
                withPlayerItem: _playerItem
            )
        }

        setResizeMode(_resizeMode)

        guard let playerViewController = _playerViewController else { return }

        if _controls {
            addPlayerViewControllerToView(playerViewController)
        }

        _playerObserver.playerViewController = playerViewController
    }

    private func addPlayerViewControllerToView(
        _ playerViewController: RCTVideoPlayerViewController
    ) {
        let viewController = self.reactViewController()
        viewController?.addChild(playerViewController)
        addSubview(playerViewController.view)

        NSLayoutConstraint.activate([
            playerViewController.view.leadingAnchor.constraint(
                equalTo: self.leadingAnchor
            ),
            playerViewController.view.trailingAnchor.constraint(
                equalTo: self.trailingAnchor
            ),
            playerViewController.view.topAnchor.constraint(
                equalTo: self.topAnchor
            ),
            playerViewController.view.bottomAnchor.constraint(
                equalTo: self.bottomAnchor
            ),
        ])
    }

    func createPlayerViewController(
        player: AVPlayer,
        withPlayerItem _: AVPlayerItem
    ) -> RCTVideoPlayerViewController {
        let viewController = RCTVideoPlayerViewController()
        viewController.showsPlaybackControls = _controls
        #if !os(tvOS)
            viewController.updatesNowPlayingInfoCenter = false
        #endif
        viewController.rctDelegate = self
        viewController.preferredOrientation = _fullscreenOrientation
        viewController.view.frame = bounds
        #if !os(tvOS) && !os(visionOS)
            if #available(iOS 16.0, macCatalyst 18.0, *) {
                // Live Text frame analysis KVO-observes currentItem.videoComposition and
                // throws NSInternalInconsistencyException when the item is replaced.
                // Disable before attaching the player so it never starts observing.
                // https://github.com/TheWidlarzGroup/react-native-video/issues/3900
                viewController.allowsVideoFrameAnalysis = false
            }
        #endif
        viewController.player = player

        if #available(iOS 16.0, tvOS 16.0, *) {
            if let initialSpeed = viewController.speeds.first(where: {
                $0.rate == _rate
            }) {
                viewController.selectSpeed(initialSpeed)
            }
        }

        setPictureInPictureAllowed(_enterPictureInPictureOnLeave, on: viewController)

        return viewController
    }

    func usePlayerLayer() {
        guard let _player else { return }

        _playerLayer = AVPlayerLayer(player: _player)
        _playerLayer?.frame = bounds
        _playerLayer?.needsDisplayOnBoundsChange = true

        setResizeMode(_resizeMode)
        _playerObserver.playerLayer = _playerLayer

        if let playerLayer = _playerLayer {
            layer.addSublayer(playerLayer)
        }

        layer.needsDisplayOnBoundsChange = true

        #if os(iOS)
            if _enterPictureInPictureOnLeave {
                _pip?.setupPipController(_playerLayer, automaticallyFromInline: _enterPictureInPictureOnLeave)
            }
        #endif
    }

    func removePlayerLayer() {
        _pip?.deinitPipController()
        _playerLayer?.removeFromSuperlayer()
        _playerLayer = nil
        _playerObserver.playerLayer = nil
    }

    @objc func setFullscreen(_ fullscreen: Bool) {
        let alreadyFullscreenPresented =
            _presentingViewController?.presentedViewController != nil

        if fullscreen && !_fullscreenPlayerPresented && _player != nil
            && !alreadyFullscreenPresented
        {
            presentFullscreen()
        } else if !fullscreen && _fullscreenPlayerPresented,
            let playerViewController = _playerViewController
        {
            dismissFullscreen(playerViewController)
        }
    }

    private func presentFullscreen() {
        if _playerViewController == nil {
            usePlayerViewController()
        }

        _playerViewController?.modalPresentationStyle = .fullScreen

        guard let viewController = findPresentingViewController(),
            let playerViewController = _playerViewController
        else { return }

        _presentingViewController = viewController
        onVideoFullscreenPlayerWillPresent?(["target": reactTag as Any])

        if _controls {
            _playerViewController?.removeFromParent()
        }

        viewController.present(playerViewController, animated: true) {
            [weak self] in
            self?.configureFullscreenPresentation()
        }
    }

    private func configureFullscreenPresentation() {
        _playerViewController?.showsPlaybackControls = true
        _fullscreenPlayerPresented = true
        _playerViewController?.autorotate = _fullscreenAutorotate

        DispatchQueue.main.async { [weak self] in
            self?.updateFullscreenLayout()
            self?.onVideoFullscreenPlayerDidPresent?([
                "target": self?.reactTag as Any
            ])
        }
    }

    private func updateFullscreenLayout() {
        guard let playerViewController = _playerViewController else { return }

        let bounds = UIScreen.main.bounds
        playerViewController.view.frame = bounds
        playerViewController.view.setNeedsLayout()
        playerViewController.view.layoutIfNeeded()

        playerViewController.contentOverlayView?.frame = bounds
        for subview in playerViewController.contentOverlayView?.subviews ?? [] {
            subview.frame = bounds
        }
    }

    private func dismissFullscreen(
        _ playerViewController: RCTVideoPlayerViewController
    ) {
        prepareForFullscreenDismissal(playerViewController)
        videoPlayerViewControllerWillDismiss(playerViewController: playerViewController)
        _presentingViewController?.dismiss(animated: true) { [weak self] in
            self?.videoPlayerViewControllerDidDismiss(
                playerViewController: playerViewController
            )
        }
        setControls(_controls)

        DispatchQueue.main.async { [weak self] in
            self?.setNeedsLayout()
            self?.layoutIfNeeded()
        }
    }

    private func findPresentingViewController() -> UIViewController? {
        var viewController = firstAvailableUIViewController()

        if viewController == nil,
            let keyWindow = RCTVideoUtils.getCurrentWindow()
        {
            viewController = keyWindow.rootViewController
            if !viewController!.children.isEmpty {
                viewController = viewController!.children.last
            }
        }

        return viewController
    }

    func setSelectedTextTrack(_ selectedTextTrack: SelectedTrackCriteria?) {
        _selectedTextTrackCriteria =
            selectedTextTrack ?? SelectedTrackCriteria.none()
        guard let source = _source else { return }

        if !source.textTracks.isEmpty {
            RCTPlayerOperations.setSideloadedText(
                player: _player,
                textTracks: source.textTracks,
                criteria: _selectedTextTrackCriteria
            )
        } else {
            Task { [weak self] in
                guard let self, let player = _player else { return }

                await RCTPlayerOperations
                    .setMediaSelectionTrackForCharacteristic(
                        player: player,
                        characteristic: .legible,
                        criteria: self._selectedTextTrackCriteria
                    )
            }
        }
    }

    func setSelectedAudioTrack(_ selectedAudioTrack: SelectedTrackCriteria?) {
        _selectedAudioTrackCriteria =
            selectedAudioTrack ?? SelectedTrackCriteria.none()
        Task {
            await RCTPlayerOperations.setMediaSelectionTrackForCharacteristic(
                player: _player,
                characteristic: AVMediaCharacteristic.audible,
                criteria: _selectedAudioTrackCriteria
            )
        }
    }

    @objc func setSelectedTextTrack(_ selectedTextTrack: NSDictionary?) {
        setSelectedTextTrack(SelectedTrackCriteria(selectedTextTrack))
    }

    @objc func setSelectedAudioTrack(_ selectedAudioTrack: NSDictionary?) {
        setSelectedAudioTrack(SelectedTrackCriteria(selectedAudioTrack))
    }

    @objc func setChapters(_ chapters: [NSDictionary]?) {
        setChapters(chapters?.map { Chapter($0) })
    }

    func setChapters(_ chapters: [Chapter]?) {
        _chapters = chapters
    }

    @objc func setPlayInBackground(_ playInBackground: Bool) {
        _playInBackground = playInBackground
    }

    @objc func setPreventsDisplaySleepDuringVideoPlayback(
        _ preventsDisplaySleepDuringVideoPlayback: Bool
    ) {
        _preventsDisplaySleepDuringVideoPlayback =
            preventsDisplaySleepDuringVideoPlayback
        applyModifiers()
    }

    @objc func setAllowsExternalPlayback(_ allowsExternalPlayback: Bool) {
        _allowsExternalPlayback = allowsExternalPlayback
        #if !os(visionOS)
            _player?.allowsExternalPlayback = _allowsExternalPlayback
        #endif
    }

    @objc func setPlayWhenInactive(_ playWhenInactive: Bool) {
        _playWhenInactive = playWhenInactive
    }

    @objc func setEnterPictureInPictureOnLeave(
        _ enterPictureInPictureOnLeave: Bool
    ) {
        #if os(iOS)
            if _enterPictureInPictureOnLeave != enterPictureInPictureOnLeave {
                _enterPictureInPictureOnLeave = enterPictureInPictureOnLeave
                AudioSessionManager.shared.playerPropertiesChanged(view: self)
            }
        #endif
    }

    @objc func setRestoreUserInterfaceForPIPStopCompletionHandler(
        _ restore: Bool
    ) {
        #if os(iOS)
            // The layer wrapper can outlive a switch to native controls. Only
            // the delegate that requested restoration retains a completion.
            _pip?.setRestoreUserInterfaceForPIPStopCompletionHandler(restore)
            _playerObserver.setRestoreUserInterfaceForPIPStopCompletionHandler(restore)
        #endif
    }

    @objc func setIgnoreSilentSwitch(_ ignoreSilentSwitch: String?) {
        _ignoreSilentSwitch = ignoreSilentSwitch ?? "inherit"
        AudioSessionManager.shared.playerPropertiesChanged(view: self)
    }

    @objc func setMixWithOthers(_ mixWithOthers: String?) {
        _mixWithOthers = mixWithOthers ?? "inherit"
        AudioSessionManager.shared.playerPropertiesChanged(view: self)
    }

    @objc func setMaxBitRate(_ maxBitRate: Float) {
        _maxBitRate = maxBitRate
        _playerItem?.preferredPeakBitRate = Double(maxBitRate)
    }

    @objc func setPreferredForwardBufferDuration(
        _ preferredForwardBufferDuration: Float
    ) {
        _preferredForwardBufferDuration = preferredForwardBufferDuration
        if #available(iOS 10.0, *) {
            _playerItem?.preferredForwardBufferDuration = TimeInterval(
                preferredForwardBufferDuration
            )
        }
    }

    @objc func setAutomaticallyWaitsToMinimizeStalling(_ waits: Bool) {
        _automaticallyWaitsToMinimizeStalling = waits
        if #available(iOS 10.0, *) {
            _player?.automaticallyWaitsToMinimizeStalling = waits
        }
    }

    @objc func setRepeat(_ repeat: Bool) {
        _repeat = `repeat`
    }

    @objc func setDisableAudioSessionManagement(
        _ disableAudioSessionManagement: Bool
    ) {
        guard _disableAudioSessionManagement != disableAudioSessionManagement else { return }
        _disableAudioSessionManagement = disableAudioSessionManagement
        AudioSessionManager.shared.managementPreferenceChanged(view: self)
    }

    @objc func setProgressUpdateInterval(_ progressUpdateInterval: Float) {
        _playerObserver.replaceTimeObserverIfSet(
            Float64(progressUpdateInterval)
        )
    }

    @objc func setSubtitleStyle(_ style: [String: Any]) {
        let subtitleStyle = SubtitleStyle.parse(from: style)
        _playerObserver.subtitleStyle = subtitleStyle
    }

    @objc func setFilter(_ filterName: String!) {
        _filterName = filterName

        guard _filterEnabled,
            let uri = _source?.uri, !uri.contains("m3u8"),
            let asset = _playerItem?.asset,
            let filter = CIFilter(name: filterName)
        else { return }

        Task {
            let composition = await RCTVideoUtils.generateVideoComposition(
                asset: asset,
                filter: filter
            )
            self._playerItem?.videoComposition = composition
        }
    }

    @objc func setFilterEnabled(_ filterEnabled: Bool) {
        _filterEnabled = filterEnabled
    }

    @objc func setFullscreenAutorotate(_ autorotate: Bool) {
        _fullscreenAutorotate = autorotate
        if _fullscreenPlayerPresented {
            _playerViewController?.autorotate = autorotate
        }
    }

    @objc func setFullscreenOrientation(_ orientation: String?) {
        _fullscreenOrientation = orientation ?? "all"
        if _fullscreenPlayerPresented {
            _playerViewController?.preferredOrientation = _fullscreenOrientation
        }
    }

    @objc func isMuted() -> Bool {
        return _muted
    }

    func setPlaybackRange(
        _ item: AVPlayerItem!,
        withCropStart cropStart: Int64?,
        withCropEnd cropEnd: Int64?
    ) {
        if let cropStart = cropStart {
            let start = CMTimeMake(value: cropStart, timescale: 1000)
            item.reversePlaybackEndTime = start
            _pendingSeekTime = Float(CMTimeGetSeconds(start))
            _pendingSeek = true
        }
        if let cropEnd = cropEnd {
            item.forwardPlaybackEndTime = CMTimeMake(
                value: cropEnd,
                timescale: 1000
            )
        }
    }

    @objc func enterPictureInPicture() {
        guard !isStartingOrShowingPictureInPicture else { return }
        if _controls || _presentingViewController != nil {
            guard let controller = _playerViewController else { return }
            setPictureInPictureAllowed(true, on: controller)
            // AVPlayerViewController starts PiP when this renderer backgrounds.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak controller] in
                guard #available(iOS 9.0, tvOS 14.0, *),
                    let self, let controller, self._playerViewController === controller,
                    controller.allowsPictureInPicturePlayback, UIApplication.shared.applicationState == .active,
                    !self.isStartingOrShowingPictureInPicture else { return }
                UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
            }
        } else {
            initPictureinPicture()?.enterPictureInPicture()
        }
    }

    @objc func exitPictureInPicture() {
        guard isPictureInPictureActive() else { return }

        _pip?.exitPictureInPicture()
        updatePictureInPictureSettings()
    }

    @objc func getCurrentPlaybackTime(
        _ resolve: @escaping RCTPromiseResolveBlock,
        _ reject: @escaping RCTPromiseRejectBlock
    ) {
        if let player = _playerItem {
            let currentTime = RCTVideoUtils.getCurrentTime(playerItem: player)
            resolve(currentTime)
        } else {
            reject("PLAYER_NOT_AVAILABLE", "Player is not initialized.", nil)
        }
    }

    @objc func save(
        _ options: NSDictionary!,
        _ resolve: @escaping RCTPromiseResolveBlock,
        _ reject: @escaping RCTPromiseRejectBlock
    ) {
        RCTVideoSave.save(
            options: options,
            resolve: resolve,
            reject: reject,
            playerItem: _playerItem
        )
    }

    func setLicenseResult(_ license: String, _ licenseUrl: String) {
        _drmManager?.setJSLicenseResult(
            license: license,
            licenseUrl: licenseUrl
        )
    }

    func setLicenseResultError(_ error: String, _ licenseUrl: String) {
        _drmManager?.setJSLicenseError(error: error, licenseUrl: licenseUrl)
    }

    @objc func setOnClick(_: Any) {}

    func handleBluetoothDisconnect() {
        AudioSessionManager.shared.updateAudioSessionConfiguration()
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        // Completely skip layout handling when in fullscreen - let iOS handle it
        guard !_fullscreenPlayerPresented else { return }

        if _controls, let playerViewController = _playerViewController {
            updatePlayerViewControllerLayout(playerViewController)
        } else {
            updatePlayerLayerLayout()
        }
    }

    private func updatePlayerViewControllerLayout(
        _ playerViewController: RCTVideoPlayerViewController
    ) {
        playerViewController.view.frame = bounds
        playerViewController.view.setNeedsLayout()
        playerViewController.view.layoutIfNeeded()

        playerViewController.contentOverlayView?.frame = bounds
        for subview in playerViewController.contentOverlayView?.subviews ?? [] {
            subview.frame = bounds
        }

        if _fullscreenPlayerPresented {
            playerViewController.preferredContentSize = CGSize(
                width: UIScreen.main.bounds.width,
                height: UIScreen.main.bounds.height
            )
        }
    }

    private func updatePlayerLayerLayout() {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0)
        _playerLayer?.frame = bounds
        CATransaction.commit()
    }

    override func removeFromSuperview() {
        cleanupPlayer()
        cleanupReferences()
        super.removeFromSuperview()
    }

    private func cleanupPlayer() {
        _player?.replaceCurrentItem(with: nil)

        if let player = _player {
            player.pause()
        }
        _playerRateObserver?.invalidate()
        _playerRateObserver = nil

        cleanupNowPlaying()

        ReactNativeVideoManager.shared.onInstanceRemoved(
            id: instanceId,
            player: _player as Any
        )
        _player = nil
    }

    private func cleanupReferences() {
        AudioSessionManager.shared.unregisterView(view: self)
        _playerItem = nil
        _source = nil
        _chapters = nil
        _selectedTextTrackCriteria = SelectedTrackCriteria.none()
        _selectedAudioTrackCriteria = SelectedTrackCriteria.none()
        _presentingViewController = nil
        _drmManager = nil
        _playerObserver.clearPlayer()

        removePlayerLayer()
        removePlayerViewController()

        _eventDispatcher = nil
        NotificationCenter.default.removeObserver(self)
    }

    func insertReactSubview(view: UIView!, atIndex: Int) {
        if _controls {
            view.frame = bounds
            _playerViewController?.contentOverlayView?.insertSubview(
                view,
                at: atIndex
            )
        } else {
            RCTLogError("video cannot have any subviews")
        }
    }

    func removeReactSubview(subview: UIView!) {
        if _controls {
            subview.removeFromSuperview()
        } else {
            RCTLog("video cannot have any subviews")
        }
    }

    func prepareForFullscreenDismissal(_ controller: AVPlayerViewController) {
        guard _playerViewController === controller, _fullscreenPlayerPresented,
            !_modalDismissalStarted else { return }
        _modalDismissalStarted = true
        _restorePlayerOnCancelledDismissal = _playerObserver.detachPlayerForFullscreenExit(controller)
    }

    func videoPlayerViewControllerWillDismiss(playerViewController: AVPlayerViewController) {
        guard _playerViewController === playerViewController, _modalDismissalStarted,
            !_modalDismissalAnnounced else { return }
        _modalDismissalAnnounced = true
        onVideoFullscreenPlayerWillDismiss?(["target": reactTag as Any])
    }

    func videoPlayerViewControllerCancelledDismissal() {
        _modalDismissalStarted = false
        _modalDismissalAnnounced = false
        _restorePlayerOnCancelledDismissal?()
        _restorePlayerOnCancelledDismissal = nil
    }

    func videoPlayerViewControllerDidDismiss(
        playerViewController: AVPlayerViewController
    ) {
        if _playerViewController == playerViewController
            && _fullscreenPlayerPresented
        {
            videoPlayerViewControllerWillDismiss(playerViewController: playerViewController)
            _fullscreenPlayerPresented = false
            _modalDismissalStarted = false
            _modalDismissalAnnounced = false
            _presentingViewController = nil
            _playerViewController = nil
            _playerObserver.playerViewController = nil
            _restorePlayerOnCancelledDismissal = nil
            applyModifiers()
            onVideoFullscreenPlayerDidDismiss?(["target": reactTag as Any])
        }
    }

    func getAdLanguage() -> String? {
        return _source?.adParams.adLanguage
    }

    func getAdTagUrl() -> String? {
        return _source?.adParams.adTagUrl
    }

    #if USE_GOOGLE_IMA
        func getContentPlayhead() -> IMAAVPlayerContentPlayhead? {
            return _contentPlayhead
        }
    #endif

    private var isStartingOrShowingPictureInPicture: Bool {
        isPictureInPictureActive() || _pip?.isStartingOrShowingPictureInPicture == true
            || _playerObserver.isStartingOrShowingPictureInPicture
    }

    private var canPlayAd: Bool {
        guard let item = _player?.currentItem, !isSetSourceOngoing, playbackPermitted,
            _adLinkOpener == nil, !_returningFromPictureInPicture, !isStartingOrShowingPictureInPicture,
            !shouldDeferManagedActivation else { return false }
        return !_paused || _adContent?.item === item
    }

    func adDidLoad(start: @escaping () -> Void) {
        if case let .postroll(item, _) = _adContent { _adContent = .postroll(item, loaded: true) }
        _pendingAdPlayback = .start(start)
        playPendingAdIfPermitted()
    }

    @discardableResult
    private func playPendingAdIfPermitted() -> Bool {
        guard let pending = _pendingAdPlayback, canPlayAd else { return false }
        _pendingAdPlayback = nil
        switch pending {
        case let .start(start): start()
        case .resume: setAdPlaybackPaused(false)
        }
        return true
    }

    func adLinkWillOpen(_ opener: NSObject) {
        if _adPlaying { _adLinkOpener = opener }
    }

    func adLinkDidClose(_ opener: NSObject) {
        guard _adLinkOpener === opener else { return }
        _adLinkOpener = nil
        requestAdResume()
    }

    private func requestAdResume() {
        guard _adPlaying else { return }
        if _pendingAdPlayback == nil { _pendingAdPlayback = .resume }
        playPendingAdIfPermitted()
    }

    // IMA's content callbacks are internal transitions, not prop changes.
    func setContentPausedForAd(_ paused: Bool) {
        if paused {
            if let item = _player?.currentItem, _adContent == nil, !_explicitlyPaused,
                !_paused || _interruptedItem === item {
                _adContent = .resumeAfterBreak(item)
            }
            _rateChangeCandidate = nil
        } else {
            let content = _adContent
            _pendingAdPlayback = nil
            _adLinkOpener = nil
            _adContent = nil
            _adPlaying = false
            if case .postroll = content {
                // A late permitted interruption end must not replay finished media.
                cancelPendingResume()
                return
            }
            guard content != nil ? content?.item === _player?.currentItem : !_paused,
                !_explicitlyPaused, !needsAudioSessionReactivation, !shouldDeferManagedActivation
            else { return }
        }
        applyPaused(paused)
        AudioSessionManager.shared.playerPropertiesChanged(view: self)
    }

    func setAdPlaying(_ adPlaying: Bool) {
        _adPlaying = adPlaying
        if adPlaying { pauseAdIfBlocked() }
    }

    // IMA may report playback after loading or PiP begins, on either side
    // of its request to hold content. Preserve the break across a temporary hold.
    func pauseAdIfBlocked() {
        guard _adPlaying, !canPlayAd else { return }
        setAdPlaybackPaused(true)
        if !_explicitlyPaused && (_playbackHeldForLoading || isStartingOrShowingPictureInPicture) {
            requestAdResume()
        }
    }

    func extractJsonWithIndex(from tracks: [TextTrack]) -> [NSDictionary]? {
        guard !tracks.isEmpty else { return nil }

        return tracks.enumerated().compactMap { index, track -> NSDictionary? in
            guard let json = track.json?.mutableCopy() as? NSMutableDictionary
            else { return nil }
            json["index"] = index
            return json
        }
    }

    func handleReadyToPlay() {
        guard let playerItem = _playerItem, let source = _source else { return }

        Task {
            await processReadyToPlay(playerItem: playerItem, source: source)
        }
    }

    private func processReadyToPlay(
        playerItem: AVPlayerItem,
        source: VideoSource
    ) async {
        if _pendingSeek {
            setSeek(NSNumber(value: _pendingSeekTime), NSNumber(value: 100))
            _pendingSeek = false
        }

        if _startPosition >= 0 {
            setSeek(NSNumber(value: _startPosition), NSNumber(value: 100))
            _startPosition = -1
        }

        if onVideoLoad != nil, _videoLoadStarted {
            await dispatchVideoLoadEvent(playerItem: playerItem, source: source)
        }

        _videoLoadStarted = false
        _playerObserver.attachPlayerEventListeners()
        applyModifiers()

        // Update Now Playing info when player item is ready
        if _showNotificationControls, let player = _player {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }

                // Re-register to ensure this player and its metadata take precedence
                NowPlayingInfoCenterManager.shared.registerPlayer(
                    player: player,
                    videoView: self
                )
                self.isNowPlayingRegistered = true

                // Force immediate metadata update with current video info
                NowPlayingInfoCenterManager.shared.updateNowPlayingInfo()
            }
        }
    }

    private func dispatchVideoLoadEvent(
        playerItem: AVPlayerItem,
        source: VideoSource
    ) async {
        var duration = Float(CMTimeGetSeconds(playerItem.asset.duration))

        if duration.isNaN || duration == 0 {
            duration =
                RCTVideoUtils.calculateSeekableDuration(_player).floatValue
            if duration.isNaN {
                duration = 0
            }
        }

        let (width, height, orientation) = await getVideoProperties(
            playerItem: playerItem
        )
        let audioTracks = await RCTVideoUtils.getAudioTrackInfo(_player)
        let textTracks = await RCTVideoUtils.getTextTrackInfo(_player)

        onVideoLoad?([
            "duration": NSNumber(value: duration),
            "currentTime": NSNumber(
                value: Float(CMTimeGetSeconds(playerItem.currentTime()))
            ),
            "canPlayReverse": NSNumber(value: playerItem.canPlayReverse),
            "canPlayFastForward": NSNumber(
                value: playerItem.canPlayFastForward
            ),
            "canPlaySlowForward": NSNumber(
                value: playerItem.canPlaySlowForward
            ),
            "canPlaySlowReverse": NSNumber(
                value: playerItem.canPlaySlowReverse
            ),
            "canStepBackward": NSNumber(value: playerItem.canStepBackward),
            "canStepForward": NSNumber(value: playerItem.canStepForward),
            "naturalSize": [
                "width": width,
                "height": height,
                "orientation": orientation,
            ],
            "audioTracks": audioTracks,
            "textTracks": extractJsonWithIndex(from: source.textTracks)
                ?? textTracks.map(\.json),
            "target": reactTag as Any,
        ])
    }

    private func getVideoProperties(playerItem: AVPlayerItem) async -> (
        Float, Float, String
    ) {
        var width: Float = 0
        var height: Float = 0

        let tracks = await RCTVideoAssetsUtils.getTracks(
            asset: playerItem.asset,
            withMediaType: .video
        )
        let presentationSize = playerItem.presentationSize

        if presentationSize.height != 0.0 {
            width = Float(presentationSize.width)
            height = Float(presentationSize.height)
        } else if let videoTrack = tracks?.first {
            let naturalSize = videoTrack.naturalSize
            width = Float(naturalSize.width)
            height = Float(naturalSize.height)
        }

        let orientation =
            width > height
            ? "landscape" : width == height ? "square" : "portrait"
        return (width, height, orientation)
    }

    func handlePlaybackFailed() {
        cleanupNowPlaying()

        guard let playerItem = _playerItem, let error = playerItem.error else {
            return
        }

        onVideoError?([
            "error": [
                "code": NSNumber(value: (error as NSError).code),
                "localizedDescription": error.localizedDescription,
                "localizedFailureReason": (error as NSError)
                    .localizedFailureReason ?? "",
                "localizedRecoverySuggestion": (error as NSError)
                    .localizedRecoverySuggestion ?? "",
                "domain": (error as NSError).domain,
            ],
            "target": reactTag as Any,
        ])
    }

    private func handleRepeat(notification: NSNotification!) {
        guard let item = notification.object as? AVPlayerItem else { return }

        let seekTime =
            _source?.cropStart != nil
            ? CMTime(value: _source!.cropStart!, timescale: 1000) : CMTime.zero

        item.seek(
            to: seekTime,
            toleranceBefore: CMTime.zero,
            toleranceAfter: CMTime.zero
        ) { [weak self] _ in
            self?.applyModifiers()
        }
    }

    func handleTimeUpdate(time _: CMTime) {
        sendProgressUpdate()
    }

    func handleReadyForDisplay(
        changeObject _: Any,
        change _: NSKeyValueObservedChange<Bool>
    ) {
        if _isBuffering {
            _isBuffering = false
        }
        onReadyForDisplay?(["target": reactTag as Any])
    }

    func handleTimeMetadataChange(timedMetadata: [AVMetadataItem]) {
        guard onTimedMetadata != nil else { return }

        let metadata = timedMetadata.compactMap { item -> [String: String?]? in
            guard let value = item.value as? String else { return nil }
            let identifier = item.identifier?.rawValue
            return ["value": value, "identifier": identifier]
        }

        onTimedMetadata?(["target": reactTag as Any, "metadata": metadata])
    }

    func handlePlayerItemStatusChange(
        playerItem _: AVPlayerItem,
        change _: NSKeyValueObservedChange<AVPlayerItem.Status>
    ) {
        guard let playerItem = _playerItem else { return }

        switch playerItem.status {
        case .readyToPlay:
            handleReadyToPlay()
        case .failed:
            handlePlaybackFailed()
        default:
            break
        }
    }

    func handlePlaybackBufferKeyEmpty(
        playerItem _: AVPlayerItem,
        change: NSKeyValueObservedChange<Bool>
    ) {
        if !_isBuffering && change.newValue == true {
            _isBuffering = true
        }
    }

    func handlePlaybackLikelyToKeepUp(
        playerItem _: AVPlayerItem,
        change _: NSKeyValueObservedChange<Bool>
    ) {
        if _isBuffering {
            _isBuffering = false
        }
    }

    func handleTimeControlStatusChange(
        player: AVPlayer,
        change _: NSKeyValueObservedChange<AVPlayer.TimeControlStatus>
    ) {
        guard player === _player else { return }
        let status = player.timeControlStatus
        // AVPlayer can report .paused during setup with no KVO oldValue.
        // Only treat it as a stop if this item was actually waiting or playing.
        // A rate reason can arrive before or after the stop observation.
        // Only an actual playback attempt can supply evidence for a new interruption.
        if status == .playing || status == .waitingToPlayAtSpecifiedRate {
            _rateChangeCandidate = player.currentItem
        }
        if status == .waitingToPlayAtSpecifiedRate {
            _waitingItem = player.currentItem
            return
        }
        guard status == .playing || status == .paused else { return }

        let wasWaiting = _waitingItem != nil && _waitingItem === player.currentItem
        if wasWaiting, status == .paused, player.rate != 0 {
            // During a resume AVPlayer can briefly report .paused at a positive
            // rate. Confirm the stop after the rate and status have settled.
            DispatchQueue.main.async { [weak self, weak player, weak item = _waitingItem] in
                guard let self, let player, let item, self._player === player,
                    self._waitingItem === item, player.currentItem === item,
                    player.timeControlStatus == .paused, player.rate == 0 else { return }
                self.updatePlaybackState(isPlaying: false, wasWaiting: true)
            }
            return
        }
        updatePlaybackState(isPlaying: status == .playing, wasWaiting: wasWaiting)
    }

    private func updatePlaybackState(isPlaying: Bool, wasWaiting: Bool) {
        _waitingItem = nil
        guard _isPlaying != isPlaying || (wasWaiting && !isPlaying) else { return }
        // Native controls can restart AVPlayer directly after a missing or denied
        // end. Confirm the session before accepting that transport transition.
        if isPlaying, needsAudioSessionReactivation {
            guard reactivateAudioSession() else {
                pausePlayer()
                return
            }
            _audioSessionInterrupted = false
            _interruptedBeforeFirstItem = false
            _playbackAwaitingSessionActivation = false
            _itemNeedingReactivation = nil
        }
        // Preserve intent for the one stop issued by the loading hold. Later
        // AVKit Play/Pause transitions on the same held item are user transport.
        let stoppedForLoading = !isPlaying && _itemPausedForLoading != nil && _itemPausedForLoading === _player?.currentItem
        _itemPausedForLoading = nil
        if !stoppedForLoading { _paused = !isPlaying }
        _isPlaying = isPlaying
        if isPlaying {
            if case .postroll(_, loaded: false) = _adContent { _adContent = nil }
            _lastPausedItem = nil
            _explicitlyPaused = false
            _interruptedItem = nil
        } else if let item = _player?.currentItem {
            if !reportsInterruptionRateReason && canPauseThroughNativeControls {
                _rateChangeCandidate = nil
            }
            // A resume can briefly cycle through waiting and paused even at
            // rate zero. Emit one observed stop per item until it plays again.
            guard _lastPausedItem !== item else { return }
            _lastPausedItem = item
        }

        onVideoPlaybackStateChanged?([
            "isPlaying": isPlaying,
            "isSeeking": _pendingSeek,
            "target": reactTag as Any,
        ])
    }

    func handlePlaybackRateChange(
        player: AVPlayer,
        change: NSKeyValueObservedChange<Float>
    ) {
        guard player.rate != change.oldValue else { return }

        onPlaybackRateChange?([
            "playbackRate": NSNumber(value: player.rate),
            "target": reactTag as Any,
        ])

        if _playbackStalled && player.rate > 0 {
            onPlaybackResume?([
                "playbackRate": NSNumber(value: player.rate),
                "target": reactTag as Any,
            ])
            _playbackStalled = false
        }
    }

    func handleVolumeChange(
        player: AVPlayer,
        change: NSKeyValueObservedChange<Float>
    ) {
        guard onVolumeChange != nil, player.volume != change.oldValue else {
            return
        }

        onVolumeChange?([
            "volume": NSNumber(value: player.volume),
            "target": reactTag as Any,
        ])
    }

    func handleExternalPlaybackActiveChange(
        player: AVPlayer,
        change _: NSKeyValueObservedChange<Bool>
    ) {
        #if !os(visionOS)
            if !_playInBackground
                && UIApplication.shared.applicationState == .background
            {
                clearPlayerFromViews()
            }

            guard onVideoExternalPlaybackChange != nil else { return }

            onVideoExternalPlaybackChange?([
                "isExternalPlaybackActive": NSNumber(
                    value: player.isExternalPlaybackActive
                ),
                "target": reactTag as Any,
            ])
        #endif
    }

    func handleViewControllerOverlayViewFrameChange(
        overlayView _: UIView,
        change: NSKeyValueObservedChange<CGRect>
    ) {
        guard let oldRect = change.oldValue,
            let newRect = change.newValue,
            !oldRect.equalTo(newRect),
            let bounds = RCTVideoUtils.getCurrentWindow()?.bounds
        else { return }

        if newRect.equalTo(bounds) {
            if !_fullscreenUncontrolPlayerPresented {
                _fullscreenUncontrolPlayerPresented = true
                onVideoFullscreenPlayerWillPresent?(["target": reactTag as Any])
                onVideoFullscreenPlayerDidPresent?(["target": reactTag as Any])
            }
        } else {
            if _fullscreenUncontrolPlayerPresented {
                _fullscreenUncontrolPlayerPresented = false
                onVideoFullscreenPlayerWillDismiss?(["target": reactTag as Any])
                onVideoFullscreenPlayerDidDismiss?(["target": reactTag as Any])
            }
        }

        if let reactVC = reactViewController() {
            reactVC.view.frame = bounds
            reactVC.view.setNeedsLayout()
        }
    }

    func handleTracksChange(
        playerItem _: AVPlayerItem,
        change _: NSKeyValueObservedChange<[AVPlayerItemTrack]>
    ) {
        guard let source = _source else { return }

        if onTextTracks != nil {
            Task {
                let textTracks = await RCTVideoUtils.getTextTrackInfo(_player)
                self.onTextTracks?([
                    "textTracks": extractJsonWithIndex(from: source.textTracks)
                        ?? textTracks.compactMap(\.json)
                ])
            }
        }

        if onAudioTracks != nil {
            Task {
                let audioTracks = await RCTVideoUtils.getAudioTrackInfo(_player)
                self.onAudioTracks?(["audioTracks": audioTracks])
            }
        }
    }

    func handleLegibleOutput(strings: [NSAttributedString]) {
        guard onTextTrackDataChanged != nil, let subtitles = strings.first
        else { return }

        onTextTrackDataChanged?(["subtitleTracks": subtitles.string])
    }

    @objc func handleDidFailToFinishPlaying(notification: NSNotification!) {
        guard onVideoError != nil,
            let error = notification.userInfo?[
                AVPlayerItemFailedToPlayToEndTimeErrorKey
            ] as? NSError
        else { return }

        onVideoError?([
            "error": [
                "code": NSNumber(value: error.code),
                "localizedDescription": error.localizedDescription,
                "localizedFailureReason": error.localizedFailureReason ?? "",
                "localizedRecoverySuggestion": error.localizedRecoverySuggestion
                    ?? "",
                "domain": error.domain,
            ],
            "target": reactTag as Any,
        ])
    }

    @objc func handlePlaybackStalled(notification _: NSNotification!) {
        onPlaybackStalled?(["target": reactTag as Any])
        _playbackStalled = true
    }

    var notifyAdLoaderOfContentEnd: (() -> Void)? {
        #if USE_GOOGLE_IMA
            return _imaAdsManager?.getAdsLoader()?.contentComplete
        #else
            return nil
        #endif
    }

    @objc func handlePlayerItemDidReachEnd(notification: NSNotification!) {
        guard let item = notification.object as? AVPlayerItem, item === _player?.currentItem,
            item !== _outgoingQueueItem else { return }

        let advanceQueue = _isQueueMode && _source?.customMetadata?.autoPlay == true
        let notifyAds = notifyAdLoaderOfContentEnd
        if !_repeat && !advanceQueue {
            if notifyAds != nil { _adContent = .postroll(item, loaded: false) }
            cancelPendingResume()
        }
        sendProgressUpdate(didEnd: true)
        onVideoEnd?(["target": reactTag as Any])

        notifyAds?()

        if _repeat {
            handleRepeat(notification: notification)
        } else if advanceQueue {
            playNextInQueue()
        } else {
            pausePlayer()
        }
    }

    @objc func handleAVPlayerAccess(notification: NSNotification!) {
        guard onVideoBandwidthUpdate != nil,
            let accessLog = (notification.object as? AVPlayerItem)?.accessLog(),
            let lastEvent = accessLog.events.last
        else { return }

        if lastEvent.indicatedBitrate != _lastBitrate {
            _lastBitrate = lastEvent.indicatedBitrate
            onVideoBandwidthUpdate?([
                "bitrate": _lastBitrate, "target": reactTag as Any,
            ])
        }
    }

}
