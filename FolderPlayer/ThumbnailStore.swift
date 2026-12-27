import UIKit
import AVFoundation

final class ThumbnailStore {
    static let shared = ThumbnailStore()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 300
    }

    func thumbnail(path: String, url: URL) async -> UIImage? {
        if let cached = cache.object(forKey: path as NSString) {
            return cached
        }
        let image = await ThumbnailStore.generate(url: url)
        if let image {
            cache.setObject(image, forKey: path as NSString)
        }
        return image
    }

    func removeAll() {
        cache.removeAllObjects()
    }

    private static func generate(url: URL) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        for seconds in [1.0, 0.0] {
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            if let result = try? await generator.image(at: time) {
                return UIImage(cgImage: result.image)
            }
        }
        return nil
    }
}