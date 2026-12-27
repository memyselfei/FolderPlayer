import Foundation
import AVKit
import AVFoundation
import SwiftUI

/// 画中画
final class PiPManager: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published var isSupported = false
    @Published var isActive = false

    private var controller: AVPictureInPictureController?
    private weak var currentLayer: AVPlayerLayer?

    func setup(player: AVPlayer, layer: AVPlayerLayer) {
        if controller != nil, currentLayer === layer { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if controller?.isPictureInPictureActive == true { return }
        currentLayer = layer
        let source = AVPictureInPictureController.ContentSource(playerLayer: layer)
        let pipController = AVPictureInPictureController(contentSource: source)
        pipController.delegate = self
        pipController.canStartPictureInPictureAutomaticallyFromInline = true
        controller = pipController
        isSupported = true
    }

    func toggle() {
        guard let controller else { return }
        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else {
            controller.startPictureInPicture()
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async { self.isActive = true }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async { self.isActive = false }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        DispatchQueue.main.async { self.isActive = false }
    }
}

/// 系统 AirPlay 路由按钮
struct AirPlayRouteButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .systemBlue
        view.prioritizesVideoDevices = true
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}