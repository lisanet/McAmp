import Cocoa

final class WinampTheme {
    // MARK: - Skin facade
    static var provider: SkinProvider!  // we always have a skin, either the default of the app bundle, or an already loaded one

    static func sprite(_ key: SpriteKey) -> NSImage? {
        provider.sprite(key)
    }

    // MARK: - Scale
    static var scale: CGFloat = 1.4

    // MARK: - Dimensions
    static let windowWidth: CGFloat = 275
    static let shadedHeight: CGFloat = 14
    static let mainPlayerHeight: CGFloat = 116
    static let equalizerHeight: CGFloat = 116
    static let playlistMinHeight: CGFloat = 232
    
    // MARK: - Composite Images, prerenderd, avoids scaling artifacts
    static var eqCompositeImage: NSImage?
    static var plvCompositeImage: NSImage?
    static var plvShadedImage: NSImage?
    static var scrollerCompositeImage: NSImage?
    
    static func invalidateCache() {
        eqCompositeImage = nil
        plvCompositeImage = nil
        plvShadedImage = nil
        scrollerCompositeImage = nil
    }
}
