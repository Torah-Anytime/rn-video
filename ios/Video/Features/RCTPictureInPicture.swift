import AVFoundation
import AVKit
import Foundation
import MediaAccessibility
import React

#if os(iOS)
    class RCTPictureInPicture: NSObject, AVPictureInPictureControllerDelegate {
        public private(set) var _pipController: AVPictureInPictureController?
        private weak var handlers: RCTPlayerObserverHandler?
        private var _restoreUserInterfaceForPIPStopCompletionHandler: ((Bool) -> Void)?
        private enum ExitRequest { case returningToApp, stopRequested }
        private var exitRequest: ExitRequest?

        private enum Phase { case idle, starting, active, stopping }
        private var phase: Phase = .idle
        var isStartingOrShowingPictureInPicture: Bool { phase != .idle }
        var isClosingPictureInPicture: Bool { phase == .stopping && exitRequest == nil }

        init(handlers: RCTPlayerObserverHandler) {
            self.handlers = handlers
        }

        func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
            guard _pipController === controller, phase == .idle else { return }
            phase = .starting
            handlers?.handlePictureInPictureWillStart()
        }

        func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError _: Error) {
            guard _pipController === controller, phase == .starting else { return }
            phase = .idle
            handlers?.handlePictureInPictureCancellation(wasActive: false)
        }

        func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
            guard _pipController === controller, phase == .starting || phase == .idle else { return }
            phase = .active
            handlers?.handlePictureInPictureEnter()
        }

        func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
            guard _pipController === controller, phase == .active else { return }
            // A foreground request after the user closed PiP must not
            // reclassify the stop already in progress as programmatic.
            phase = .stopping
        }

        func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
            guard _pipController === controller, phase != .idle else { return }
            let wasActive = phase == .active || phase == .stopping
            phase = .idle
            if wasActive {
                handlers?.handlePictureInPictureExit()
            } else {
                handlers?.handlePictureInPictureCancellation(wasActive: false)
            }
            exitRequest = nil
        }

        func pictureInPictureController(
            _ controller: AVPictureInPictureController,
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
        ) {
            guard _pipController === controller, let handlers else {
                completionHandler(false)
                return
            }
            _restoreUserInterfaceForPIPStopCompletionHandler = completionHandler
            handlers.handleRestoreUserInterfaceForPictureInPictureStop()
        }

        func setRestoreUserInterfaceForPIPStopCompletionHandler(_ restore: Bool) {
            guard let _restoreUserInterfaceForPIPStopCompletionHandler else { return }
            self._restoreUserInterfaceForPIPStopCompletionHandler = nil
            _restoreUserInterfaceForPIPStopCompletionHandler(restore)
        }

        func setupPipController(_ playerLayer: AVPlayerLayer?, automaticallyFromInline: Bool = false) {
            guard let playerLayer, _pipController?.playerLayer !== playerLayer,
                AVPictureInPictureController.isPictureInPictureSupported() else { return }
            deinitPipController()
            _pipController = AVPictureInPictureController(playerLayer: playerLayer)
            setAutomaticEntry(automaticallyFromInline)
            _pipController?.delegate = self
        }

        func setAutomaticEntry(_ enabled: Bool) {
            if #available(iOS 14.2, *) {
                _pipController?.canStartPictureInPictureAutomaticallyFromInline = enabled
            }
        }

        private func detachController() {
            _pipController?.delegate = nil
            _pipController = nil
            phase = .idle
            setRestoreUserInterfaceForPIPStopCompletionHandler(false)
        }

        func deinitPipController() {
            let heldPlayback = isStartingOrShowingPictureInPicture
            let wasActive = phase == .active || phase == .stopping
            detachController()
            exitRequest = nil
            if heldPlayback { handlers?.handlePictureInPictureCancellation(wasActive: wasActive) }
        }

        func enterPictureInPicture() {
            guard let controller = _pipController, phase == .idle, !controller.isPictureInPictureActive else { return }
            if controller.isPictureInPicturePossible {
                pictureInPictureControllerWillStartPictureInPicture(controller)
            }
            controller.startPictureInPicture()
        }

        func pictureInPictureWillEnterForeground() {
            // AVKit may stop before activation. A previous willStop still belongs to X.
            if phase == .active && exitRequest == nil { exitRequest = .returningToApp }
        }

        func pictureInPictureDidEnterBackground() {
            if phase != .stopping && exitRequest == .returningToApp { exitRequest = nil }
        }

        func exitPictureInPicture() {
            guard let controller = _pipController, phase != .stopping, exitRequest != .stopRequested,
                phase == .active || controller.isPictureInPictureActive else { return }
            exitRequest = .stopRequested
            // Keep AVKit's controller alive until didStop. Dismissing its
            // renderer asynchronously can otherwise pause a freshly resumed ad.
            controller.stopPictureInPicture()
        }

        func isProgrammaticExit() -> Bool {
            return exitRequest != nil
        }
    }
#else
    class RCTPictureInPicture: NSObject {
        public let _pipController: NSObject? = nil
        var isStartingOrShowingPictureInPicture: Bool { false }
        var isClosingPictureInPicture: Bool { false }

        func setRestoreUserInterfaceForPIPStopCompletionHandler(_: Bool) {}
        func setupPipController(_: AVPlayerLayer?, automaticallyFromInline _: Bool = false) {}
        func setAutomaticEntry(_: Bool) {}
        func deinitPipController() {}
        func enterPictureInPicture() {}
        func pictureInPictureWillEnterForeground() {}
        func pictureInPictureDidEnterBackground() {}
        func exitPictureInPicture() {}
        func isProgrammaticExit() -> Bool { return false }
    }
#endif
