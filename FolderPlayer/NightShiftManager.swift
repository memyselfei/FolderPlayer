import UIKit

/// 夜间护眼：给所有窗口叠一层暖色滤镜（不影响触摸）
final class NightShiftManager {
    static let shared = NightShiftManager()
    private let overlayTag = 92841

    private init() {}

    func apply(enabled: Bool, intensity: Double) {
        DispatchQueue.main.async {
            let clamped = CGFloat(min(max(intensity, 0.05), 1.0))
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene else { continue }
                for window in windowScene.windows {
                    self.apply(enabled: enabled, intensity: clamped, to: window)
                }
            }
        }
    }

    private func apply(enabled: Bool, intensity: CGFloat, to window: UIWindow) {
        if let existing = window.viewWithTag(overlayTag) {
            if enabled {
                existing.isHidden = false
                existing.backgroundColor = tint(intensity)
            } else {
                existing.removeFromSuperview()
            }
            return
        }
        guard enabled else { return }
        let overlay = UIView(frame: window.bounds)
        overlay.tag = overlayTag
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.isUserInteractionEnabled = false
        overlay.backgroundColor = tint(intensity)
        window.addSubview(overlay)
    }

    private func tint(_ intensity: CGFloat) -> UIColor {
        UIColor(red: 1.0, green: 0.56, blue: 0.16, alpha: 0.04 + 0.16 * intensity)
    }
}