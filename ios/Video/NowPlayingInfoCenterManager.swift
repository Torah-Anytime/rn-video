import Foundation
import MediaPlayer

class NowPlayingInfoCenterManager {
    static let shared = NowPlayingInfoCenterManager()
    
    // MARK: - Properties
    private weak var currentPlayer: AVPlayer?
    private let playerViews = NSMapTable<AVPlayer, RCTVideo>.weakToWeakObjects()
    private var currentVideoView: RCTVideo? {
        guard let player = currentPlayer, let view = playerViews.object(forKey: player),
            view._player === player else { return nil }
        return view
    }
    
    private var observers: [Int: NSKeyValueObservation] = [:]
    private var playbackObserver: Any?
    
    // Remote command targets
    private var commandTargets: [Any?] = []
    private let remoteCommandCenter = MPRemoteCommandCenter.shared()
    
    // Debouncing properties
    private var lastUpdateTime: CFTimeInterval = 0
    private var updateTimer: Timer?
    
    // Artwork cache
    private var artworkCache: [String: MPMediaItemArtwork] = [:]
    private let artworkCacheQueue = DispatchQueue(label: "com.video.artworkCache", attributes: .concurrent)
    
    var receivingRemoteControlEvents = false {
        didSet {
            if receivingRemoteControlEvents {
                AudioSessionManager.shared.setRemoteControlEventsActive(true)
                UIApplication.shared.beginReceivingRemoteControlEvents()
            } else {
                UIApplication.shared.endReceivingRemoteControlEvents()
                AudioSessionManager.shared.setRemoteControlEventsActive(false)
            }
        }
    }
    
    deinit {
        // Ensure cleanup happens on main thread to prevent timer-related crashes
        if Thread.isMainThread {
            cleanup()
        } else {
            DispatchQueue.main.sync {
                cleanup()
            }
        }
    }
    
    // MARK: - Player Management
    func registerPlayer(player: AVPlayer, videoView: RCTVideo) {
        // Debounce metadata refreshes only. Every registered player needs its
        // own view when a rate change makes it the remote command target.
        let isNew = playerViews.object(forKey: player) == nil
        playerViews.setObject(videoView, forKey: player)
        if isNew {
            enableRemoteControlEvents()
            setupPlayerObserver(player)
        }

        if currentPlayer === player {
            debouncedUpdateNowPlayingInfo()
        } else if currentPlayer == nil || player.rate > 0 {
            setCurrentPlayer(player: player)
        }
    }

    func removePlayer(player: AVPlayer) {
        removePlayerObserver(player)
        playerViews.removeObject(forKey: player)

        if currentPlayer === player {
            removePlaybackObserver()
            currentPlayer = nil
            findNewCurrentPlayer()
            debouncedUpdateNowPlayingInfo()
        }

        if playerViews.count == 0 {
            cleanup()
        }
    }

    // MARK: - Cleanup
    public func cleanup() {
        // Clean up in proper order to prevent crashes
        cleanupTimer()
        invalidateCommandTargets()
        cleanupPlayersAndObservers()
        clearNowPlayingInfo()
        receivingRemoteControlEvents = false
        currentPlayer = nil
    }
    
    private func cleanupTimer() {
        DispatchQueue.main.async { [weak self] in
            self?.updateTimer?.invalidate()
            self?.updateTimer = nil
        }
    }
    
    private func cleanupPlayersAndObservers() {
        removePlaybackObserver()
        observers.removeAll()
        playerViews.removeAllObjects()
    }

    // MARK: - Private Player Management
    private func setCurrentPlayer(player: AVPlayer) {
        guard player !== currentPlayer else { return }

        removePlaybackObserver()
        currentPlayer = player

        registerCommandTargets()
        debouncedUpdateNowPlayingInfo()
        setupPlaybackObserver(player)
    }
    
    private func enableRemoteControlEvents() {
        if !receivingRemoteControlEvents {
            receivingRemoteControlEvents = true
        }
    }
    
    private func setupPlayerObserver(_ player: AVPlayer) {
        if let oldObserver = observers[player.hashValue] {
            oldObserver.invalidate()
        }
        observers[player.hashValue] = observePlayerRate(player)
    }
    
    private func removePlayerObserver(_ player: AVPlayer) {
        observers[player.hashValue]?.invalidate()
        observers.removeValue(forKey: player.hashValue)
    }
    
    private func setupPlaybackObserver(_ player: AVPlayer) {
        playbackObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 2),
            queue: .global(),
            using: { [weak self] _ in
                self?.debouncedUpdateNowPlayingInfo()
            }
        )
    }
    
    private func removePlaybackObserver() {
        if let observer = playbackObserver {
            currentPlayer?.removeTimeObserver(observer)
            playbackObserver = nil
        }
    }
    
    // MARK: - Command Registration
    private func registerCommandTargets() {
        invalidateCommandTargets()
        
        let commands: [(MPRemoteCommand, (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus)] = [
            (remoteCommandCenter.playCommand, { [weak self] _ in self?.playFromRemote() ?? .commandFailed }),
            (remoteCommandCenter.pauseCommand, { [weak self] _ in self?.pauseFromRemote() ?? .commandFailed }),
            (remoteCommandCenter.previousTrackCommand, createPreviousTrackTarget()),
            (remoteCommandCenter.nextTrackCommand, createNextTrackTarget()),
            (remoteCommandCenter.changePlaybackPositionCommand, createPlaybackPositionTarget()),
            (remoteCommandCenter.togglePlayPauseCommand, { [weak self] _ in
                self?.toggleFromRemote() ?? .commandFailed
            })
        ]
        
        commandTargets = commands.map { command, target in
            command.addTarget(handler: target)
        }
        
        enableRemoteCommands()
    }
    
    private func enableRemoteCommands() {
        remoteCommandCenter.playCommand.isEnabled = true
        remoteCommandCenter.pauseCommand.isEnabled = true
        remoteCommandCenter.nextTrackCommand.isEnabled = true
        remoteCommandCenter.previousTrackCommand.isEnabled = true
        remoteCommandCenter.changePlaybackPositionCommand.isEnabled = true
        remoteCommandCenter.togglePlayPauseCommand.isEnabled = true
    }
    
    private func invalidateCommandTargets() {
        let commands = [
            remoteCommandCenter.playCommand,
            remoteCommandCenter.pauseCommand,
            remoteCommandCenter.previousTrackCommand,
            remoteCommandCenter.nextTrackCommand,
            remoteCommandCenter.changePlaybackPositionCommand,
            remoteCommandCenter.togglePlayPauseCommand
        ]
        
        for (command, target) in zip(commands, commandTargets) {
            command.removeTarget(target)
        }
        commandTargets.removeAll()
        
        if !receivingRemoteControlEvents {
            commands.forEach { $0.isEnabled = false }
        }
    }
    
    // MARK: - Command Target Factories
    func playFromRemote() -> MPRemoteCommandHandlerStatus {
        guard let view = currentVideoView, !view.isPlayingForRemoteCommands,
            view.resumeFromCommand() else { return .commandFailed }
        updateNowPlayingInfo()
        return .success
    }

    func pauseFromRemote() -> MPRemoteCommandHandlerStatus {
        guard let view = currentVideoView, view.pauseFromCommand() else { return .commandFailed }
        updateNowPlayingInfo()
        return .success
    }

    func toggleFromRemote() -> MPRemoteCommandHandlerStatus {
        guard let view = currentVideoView else { return .commandFailed }
        return view.shouldPauseOnRemoteToggle ? pauseFromRemote() : playFromRemote()
    }

    private func createPreviousTrackTarget() -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        return { [weak self] _ in
            guard let self = self else { return .commandFailed }
            
            if let videoView = self.currentVideoView, videoView._isQueueMode {
                DispatchQueue.main.async {
                    videoView.handlePreviousTrack()
                }
            } else {
                NotificationCenter.default.post(name: NSNotification.Name("RCTVideo.previousTrack"), object: nil)
            }
            
            return .success
        }
    }
    
    private func createNextTrackTarget() -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        return { [weak self] _ in
            guard let self = self else { return .commandFailed }
            
            if let videoView = self.currentVideoView, videoView._isQueueMode {
                DispatchQueue.main.async {
                    videoView.handleNextTrack()
                }
            } else {
                NotificationCenter.default.post(name: NSNotification.Name("RCTVideo.nextTrack"), object: nil)
            }
            
            return .success
        }
    }
    
    private func createPlaybackPositionTarget() -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        return { [weak self] event in
            guard let self = self,
                  let player = self.currentPlayer,
                  let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            
            let time = CMTime(seconds: positionEvent.positionTime, preferredTimescale: CMTimeScale.max)
            player.seek(to: time, completionHandler: { _ in
                self.updateNowPlayingInfo()
            })
            return .success
        }
    }
    
    // MARK: - Now Playing Info Updates
    private func debouncedUpdateNowPlayingInfo() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            self.updateTimer?.invalidate()
            self.updateTimer = nil

            let delay = self.currentVideoView?._isQueueMode == true ? 0.5 : 0.3

            self.updateTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                self?.updateNowPlayingInfo()
            }
        }
    }
    
    public func updateNowPlayingInfo() {
        let currentTime = CACurrentMediaTime()
        
        // Throttle updates to max 3 times per second
        guard currentTime - lastUpdateTime >= 0.33 else { return }
        lastUpdateTime = currentTime
        
        guard let player = currentPlayer,
              let currentItem = player.currentItem,
              currentItem.status == .readyToPlay else {
            clearNowPlayingInfo()
            return
        }
        
        // Extract metadata on a background queue to avoid blocking the main thread
        // with synchronous XPC calls to AVAsset.commonMetadata
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            
            let metadata = self.extractMetadata(from: currentItem)
            let title = self.extractTitle(from: metadata)
            let artist = self.extractArtist(from: metadata)
            
            let duration = currentItem.duration.seconds
            let currentTimeSeconds = currentItem.currentTime().seconds
            
            // Extract artwork asynchronously with completion handler ✅
            self.extractArtwork(from: metadata) { artwork in
                let newNowPlayingInfo: [String: Any] = [
                    MPMediaItemPropertyTitle: title,
                    MPMediaItemPropertyArtist: artist,
                    MPMediaItemPropertyArtwork: artwork,
                    MPMediaItemPropertyPlaybackDuration: duration.isFinite ? duration : 0,
                    MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTimeSeconds.isFinite ? currentTimeSeconds.rounded() : 0,
                    MPNowPlayingInfoPropertyPlaybackRate: player.rate,
                    MPNowPlayingInfoPropertyIsLiveStream: CMTIME_IS_INDEFINITE(currentItem.asset.duration)
                ]
                
                // Update MPNowPlayingInfoCenter on the main thread
                DispatchQueue.main.async { [weak self] in
                    self?.updateNowPlayingInfoIfNeeded(newInfo: newNowPlayingInfo, title: title, artist: artist)
                }
            }
        }
    }
    
    // MARK: - Metadata Extraction
    private func extractMetadata(from item: AVPlayerItem) -> [AVMetadataItem] {
        let commonItems = processMetadataItems(item.asset.commonMetadata)
        let externalItems = processMetadataItems(item.externalMetadata)
        
        return Array(commonItems.merging(externalItems) { _, new in new }.values)
    }
    
    private func processMetadataItems(_ items: [AVMetadataItem]) -> [String: AVMetadataItem] {
        var result = [String: AVMetadataItem]()
        
        for item in items {
            guard let id = item.identifier?.rawValue,
                  !id.isEmpty,
                  result[id] == nil,
                  !id.contains("iTunSMPB"),
                  !id.contains("iTunNORM") else {
                continue
            }
            result[id] = item
        }
        
        return result
    }
    
    private func extractTitle(from metadata: [AVMetadataItem]) -> String {
        return AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle)
            .first?.stringValue ?? "Unknown Title"
    }
    
    private func extractArtist(from metadata: [AVMetadataItem]) -> String {
        return AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtist)
            .first?.stringValue ?? "Unknown Artist"
    }
    
    private func extractArtwork(from metadata: [AVMetadataItem], completion: @escaping (MPMediaItemArtwork) -> Void) {
        // Create a cache key from metadata identifiers
        let cacheKey = metadata.compactMap { $0.identifier?.rawValue }.sorted().joined(separator: "_")
        
        // Check cache first (thread-safe read)
        artworkCacheQueue.sync {
            if let cachedArtwork = artworkCache[cacheKey] {
                completion(cachedArtwork)
                return
            }
        }
        
        // Perform expensive operations on background queue
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let artwork: MPMediaItemArtwork
            
            // Extract image data on background thread to avoid blocking main thread
            if let imageData = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork)
                .first?.dataValue,
               let image = UIImage(data: imageData) {
                artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            } else {
                let defaultImage = UIImage(systemName: "music.note") ?? UIImage()
                artwork = MPMediaItemArtwork(boundsSize: defaultImage.size) { _ in defaultImage }
            }
            
            // Store in cache (thread-safe write)
            self?.artworkCacheQueue.async(flags: .barrier) { [weak self] in
                self?.artworkCache[cacheKey] = artwork
            }
            
            // Return the artwork
            completion(artwork)
        }
    }
    
    private func updateNowPlayingInfoIfNeeded(newInfo: [String: Any], title: String, artist: String) {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = newInfo
    }
    
    private func clearNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [:]
    }
    
    // MARK: - Player Observation
    private func findNewCurrentPlayer() {
        if let newPlayer = playerViews.keyEnumerator().allObjects.compactMap({ $0 as? AVPlayer }).first(where: { $0.rate != 0 }) {
            setCurrentPlayer(player: newPlayer)
        }
    }
    
    private func observePlayerRate(_ player: AVPlayer) -> NSKeyValueObservation {
        return player.observe(\.rate, options: [.new]) { [weak self] observedPlayer, change in
            guard let self = self, let rate = change.newValue else { return }
            
            if rate != 0 && self.currentPlayer != observedPlayer {
                self.setCurrentPlayer(player: observedPlayer)
                return
            }
            
            if rate == 0 && self.currentPlayer == observedPlayer {
                self.findNewCurrentPlayer()
            }
            
            self.debouncedUpdateNowPlayingInfo()
        }
    }
}
