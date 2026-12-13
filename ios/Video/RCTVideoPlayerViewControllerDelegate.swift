import AVKit
import Foundation

protocol RCTVideoPlayerViewControllerDelegate: AnyObject {
    func prepareForFullscreenDismissal(_ controller: AVPlayerViewController)
    func videoPlayerViewControllerWillDismiss(playerViewController: AVPlayerViewController)
    func videoPlayerViewControllerCancelledDismissal()
    func videoPlayerViewControllerDidDismiss(playerViewController: AVPlayerViewController)
}
