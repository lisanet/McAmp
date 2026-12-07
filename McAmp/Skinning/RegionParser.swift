// McAmp/Skinning/RegionParser.swift
// Parses region.txt [Normal] section into a Y-flipped CGPoint polygon. See spec §3.

import CoreGraphics
import Foundation

enum RegionParser {
    /// Parses a section from region.txt (e.g. "normal", "equalizer") into one or more
    /// Y-flipped polygons — the union of which forms the window mask. `numpoints` is a
    /// comma-separated list of vertex counts, one per polygon, and `pointlist` concatenates
    /// the polygons' points in order.
    /// Returns nil when the section is absent or contains no valid polygon.
    static func parseWindowRegion(_ text: String, window: String, windowHeight: CGFloat = 116) -> [[CGPoint]]? {
        let ini = IniParser.parse(text)
        guard let section = ini[window.lowercased()],
              let numpointsStr = section["numpoints"],
              let pointlistStr = section["pointlist"] else { return nil }

        let counts = numpointsStr
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard !counts.isEmpty else { return nil }

        // PointList is a flat stream of coordinates delimited by commas, whitespace, or both.
        // Single-polygon regions write "x,y, x,y, ..." and multi-polygon regions separate points
        // with commas and polygons with spaces, so we can't treat whitespace as the pair delimiter.
        // Flatten the entire list into numbers, then pair them positionally.
        let numbers = pointlistStr
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .compactMap { Double($0) }

        var coords: [CGPoint] = []
        coords.reserveCapacity(numbers.count / 2)
        var i = 0
        while i + 1 < numbers.count {
            // Y-flip: Winamp Y=0 is top, macOS Y=0 is bottom
            coords.append(CGPoint(x: numbers[i], y: windowHeight - numbers[i + 1]))
            i += 2
        }

        var polygons: [[CGPoint]] = []
        var cursor = 0
        for count in counts {
            // `count` comes from untrusted skin data — compare via subtraction,
            // `cursor + count` could overflow Int and trap on a hostile NumPoints.
            guard count >= 3, count <= coords.count - cursor else { break }
            polygons.append(Array(coords[cursor..<(cursor + count)]))
            cursor += count
        }
        return polygons.isEmpty ? nil : polygons
    }

    /// Stretches Y-flipped base-sized (`275 x 116`) playlist region polygons to `targetSize`
    /// matching `PlaylistView`'s tiled layout:
    /// - Top horizontal left row tile is `20` px wide, so left 20 px stay fixed
    /// - Top horizontal middle tile is `100` px wide and starts at `87.5`. It moves dx/2 to stay in this wdth an in the middle of the title bar
    ///   range has to be inside the tile so 87 to 188 is
    /// - Bottom horizontal row left tile is `125` px wide, so left `125` px stay fixed (`x <= 125`); points further right (`x > 125`)
    ///   shift right by `max(0, targetSize.width - 275)`.
    /// - Vertical (AppKit bottom-up): top `20` px (`y >= baseSize.height - 20`) stay anchored
    ///   to the top edge by shifting up by `max(0, targetSize.height - 116)`; points below stay
    ///   anchored to the bottom edge.
    static func stretchedPlaylistPolygons(
        _ polygons: [[CGPoint]],
        to targetSize: CGSize,
        baseSize: CGSize = CGSize(width: WinampTheme.windowWidth, height: 116),
        bottomFixedW: CGFloat = 125,
        topRangeStart: CGFloat = 87,
        topRangeEnd: CGFloat = 199,
        topTileH: CGFloat = 20
    ) -> [[CGPoint]] {
        let dx = max(0, targetSize.width - baseSize.width)
        let dy = max(0, targetSize.height - baseSize.height)
        guard dx != 0 || dy != 0 else { return polygons }

        let topFixedH = baseSize.height - topTileH
        return polygons.map { poly in
            poly.map { p in
                var nx: CGFloat = 0
                if p.y < topFixedH {
                    // bottom row
                    nx = p.x > bottomFixedW ? p.x + dx : p.x
                } else {
                    // middle tile only moves dx/2
                    if p.x > topRangeStart && p.x < topRangeEnd {
                        nx = p.x + (dx / 2)
                    } else {
                        nx = p.x > 20 ? p.x + dx : p.x
                    }
                }
                // sides
                let ny = p.y >= topFixedH ? p.y + dy : p.y
                
                return CGPoint(
                    x: nx,
                    y: ny
                )
            }
        }
    }
}
