import AppKit
import Foundation
import Testing
import ZIPFoundation
@testable import McAmp

@MainActor
@Suite("Window region parsing and masking")
struct RegionMaskTests {

    private static let sampleRegionTxt = """
    [Normal]
    NumPoints=12
    PointList=0,0, 275,0, 275,113, 265,113, 265,116, 210,116, 210,113, 64,113, 64,116, 10,116, 10,113, 0,113,
    [Equalizer]
    NumPoints=12
    PointList=0,0, 275,0, 275,113, 265,113, 265,116, 210,116, 210,113, 64,113, 64,116, 10,116, 10,113, 0,113,
    [Playlist]
    NumPoints=12
    PointList=0,0, 275,0, 275,113, 265,113, 265,116, 210,116, 210,113, 64,113, 64,116, 10,116, 10,113, 0,113,
    """

    private func makeMinimalSkinArchive(regionText: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RegionMaskTest-\(UUID().uuidString).wsz")
        let archive = try Archive(url: url, accessMode: .create)

        // Minimal 1x1 24-bit BMP for required main.bmp
        let bmp = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 1,
            pixelsHigh: 1,
            bitsPerSample: 8,
            samplesPerPixel: 3,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        let bmpData = bmp.representation(using: .bmp, properties: [:])!
        try archive.addEntry(with: "main.bmp", type: .file, uncompressedSize: Int64(bmpData.count)) { position, size in
            bmpData.subdata(in: Int(position)..<Int(position) + size)
        }

        let regionData = Data(regionText.utf8)
        try archive.addEntry(with: "region.txt", type: .file, uncompressedSize: Int64(regionData.count)) { position, size in
            regionData.subdata(in: Int(position)..<Int(position) + size)
        }
        return url
    }

    @Test func parsesNormalAndEqualizerRegions() {
        let normal = RegionParser.parseWindowRegion(Self.sampleRegionTxt, window: "normal", windowHeight: 116)
        let eq = RegionParser.parseWindowRegion(Self.sampleRegionTxt, window: "equalizer", windowHeight: 116)

        #expect(normal?.count == 1)
        #expect(normal?[0].count == 12)
        #expect(normal?[0].first == CGPoint(x: 0, y: 116))
        #expect(normal?[0][2] == CGPoint(x: 275, y: 3))

        #expect(eq?.count == 1)
        #expect(eq?[0].count == 12)
        #expect(eq == normal)
    }

    @Test func multiPolygonRegionFormatParsesAllPolygons() {
        // Multi-polygon format: points are comma-separated within a polygon and
        // polygons are separated by spaces (Winamp region.txt allows both delimiters).
        let multiPoly = """
        [Normal]
        NumPoints=4,4,4
        PointList=0,0,275,0,275,113,0,113 20,112,60,112,60,116,20,116 215,112,255,112,255,116,215,116
        """

        let parsed = RegionParser.parseWindowRegion(multiPoly, window: "normal", windowHeight: 116)
        #expect(parsed?.count == 3)
        // Y-flipped: Winamp y=0 (top) maps to macOS y=116, y=113 maps to y=3, y=116 maps to y=0.
        #expect(parsed?[0] == [
            CGPoint(x: 0, y: 116),
            CGPoint(x: 275, y: 116),
            CGPoint(x: 275, y: 3),
            CGPoint(x: 0, y: 3),
        ])
        #expect(parsed?[1] == [
            CGPoint(x: 20, y: 4),
            CGPoint(x: 60, y: 4),
            CGPoint(x: 60, y: 0),
            CGPoint(x: 20, y: 0),
        ])
        #expect(parsed?[2] == [
            CGPoint(x: 215, y: 4),
            CGPoint(x: 255, y: 4),
            CGPoint(x: 255, y: 0),
            CGPoint(x: 215, y: 0),
        ])
    }

    @Test func multiPolygonAndSinglePolygonFormatsParseIdentically() {
        // The same geometry written in both delimiter styles must yield the same polygons:
        // the parser flattens all delimiters into one coordinate stream.
        let singleStyle = """
        [Normal]
        NumPoints=4,4,4
        PointList=0,0, 275,0, 275,113, 0,113, 20,112, 60,112, 60,116, 20,116, 215,112, 255,112, 255,116, 215,116,
        """
        let multiStyle = """
        [Normal]
        NumPoints=4,4,4
        PointList=0,0,275,0,275,113,0,113 20,112,60,112,60,116,20,116 215,112,255,112,255,116,215,116
        """

        let a = RegionParser.parseWindowRegion(singleStyle, window: "normal", windowHeight: 116)
        let b = RegionParser.parseWindowRegion(multiStyle, window: "normal", windowHeight: 116)
        #expect(a != nil)
        #expect(a == b)
        #expect(a?.count == 3)
    }

    @Test func classicSkinBuildsEqMainAndStretchedPlaylistBezierPaths() {
        let normal = RegionParser.parseWindowRegion(Self.sampleRegionTxt, window: "normal", windowHeight: 116)
        let eq = RegionParser.parseWindowRegion(Self.sampleRegionTxt, window: "equalizer", windowHeight: 116)
        let pl = RegionParser.parseWindowRegion(Self.sampleRegionTxt, window: "playlist", windowHeight: 116)
        let model = SkinModel(
            images: [:],
            viscolors: PlaylistStyle.defaultViscolors,
            playlistStyle: .default,
            mainWindowRegion: normal, 
            mainShadeRegion: normal,
            eqWindowRegion: eq,
            eqShadeRegion: eq,
            plWindowRegion: pl,
            plShadeRegion: pl,
            eqGraphLineColors: [],
            eqPreampLineColor: .green
        )
        let skin = WinampClassicSkin(model: model)
        #expect(skin.mainWindowRegion != nil)
        #expect(skin.eqWindowRegion != nil)

        let basePath = skin.plWindowRegion(for: NSSize(width: 275, height: 116))
        #expect(basePath?.bounds == NSRect(x: 0, y: 0, width: 275, height: 116))

        let resizedPath = skin.plWindowRegion(for: NSSize(width: 325, height: 174))
        #expect(resizedPath?.bounds == NSRect(x: 0, y: 0, width: 325, height: 174))
    }

    @Test func stretchedPlaylistPolygonsPreserveLeftTopAndRightBottomAnchors() {
        let base = [
            [
                CGPoint(x: 0, y: 116),    // top-left (y_top = 0)
                CGPoint(x: 20, y: 96),    // top band boundary (y_top = 20)
                CGPoint(x: 20, y: 95),    // below top band (y_top = 21)
                CGPoint(x: 125, y: 3),    // left-125 boundary
                CGPoint(x: 126, y: 3),    // right-side stretch start
                CGPoint(x: 275, y: 116),  // top-right
                CGPoint(x: 265, y: 0),    // bottom-right foot
                CGPoint(x: 64, y: 0),     // bottom-left foot
            ]
        ]

        let stretched = RegionParser.stretchedPlaylistPolygons(base, to: CGSize(width: 325, height: 174))
        let pts = stretched[0]
        #expect(pts[0] == CGPoint(x: 0, y: 174))
        #expect(pts[1] == CGPoint(x: 20, y: 154))
        #expect(pts[2] == CGPoint(x: 20, y: 95))
        #expect(pts[3] == CGPoint(x: 125, y: 3))
        #expect(pts[4] == CGPoint(x: 176, y: 3))
        #expect(pts[5] == CGPoint(x: 325, y: 174))
        #expect(pts[6] == CGPoint(x: 315, y: 0))
        #expect(pts[7] == CGPoint(x: 64, y: 0))
    }

    @Test func equalizerWindowBecomesTransparentWhenMaskedWithoutMutatingMainWindow() throws {
        let skinURL = try makeMinimalSkinArchive(regionText: Self.sampleRegionTxt)
        defer { try? FileManager.default.removeItem(at: skinURL) }

        let previousSkin = SkinManager.shared.currentSkin
        try SkinManager.shared.loadSkinSync(from: skinURL)
        defer {
            if let bundled = Bundle.main.url(forResource: "base-2.91", withExtension: "wsz"), previousSkin != nil {
                try? SkinManager.shared.loadSkinSync(from: bundled)
            }
        }

        let mainWindow = MainWindow()
        mainWindow.applyRegionMaskFromCurrentSkin()

        let eqWindow = try #require(mainWindow.equalizerView.window)
        #expect(eqWindow !== mainWindow)
        #expect(mainWindow.mainPlayerView.layer?.mask != nil)
        #expect(mainWindow.isOpaque == false)
        #expect(mainWindow.backgroundColor == .clear)

        #expect(mainWindow.equalizerView.layer?.mask != nil)
        #expect(eqWindow.isOpaque == false)
        #expect(eqWindow.backgroundColor == .clear)

        // Shading the equalizer must restore opacity on eqWindow only, not on mainWindow.
        mainWindow.equalizerView.isShaded = true
        mainWindow.applyEqRegionMaskFromCurrentSkin()

        #expect(mainWindow.equalizerView.layer?.mask == nil)
        #expect(eqWindow.isOpaque == true)
        #expect(mainWindow.mainPlayerView.layer?.mask != nil)
        #expect(mainWindow.isOpaque == false)

        // Playlist mask must track logical resizes and shade state.
        let plWindow = try #require(mainWindow.playlistView.window)
        let plMask = try #require(mainWindow.playlistView.layer?.mask as? CAShapeLayer)
        #expect(plWindow.isOpaque == false)
        #expect(plWindow.backgroundColor == .clear)
        #expect(plMask.path?.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 275, height: 116))

        mainWindow.setPlaylistLogicalSize(width: 325, height: 174)
        let resizedPlMask = try #require(mainWindow.playlistView.layer?.mask as? CAShapeLayer)
        #expect(resizedPlMask.path?.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 325, height: 174))
        #expect(plWindow.isOpaque == false)

        mainWindow.playlistView.isShaded = true
        mainWindow.applyPlRegionMaskFromCurrentSkin()
        #expect(mainWindow.playlistView.layer?.mask == nil)
        #expect(plWindow.isOpaque == true)
    }
}
