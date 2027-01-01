import Foundation
import MediaPlayer
#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

enum SystemMediaArtwork {
    /// MediaPlayer calls the synchronous provider on its own queue. Keep its
    /// construction outside MainActor so the closure never inherits UI isolation.
    nonisolated static func make(image: CGImage) -> MPMediaItemArtwork {
        #if os(macOS)
            let image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        #else
            let image = UIImage(cgImage: image)
        #endif
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
