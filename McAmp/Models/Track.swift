import Foundation
import AVFoundation

struct Track: Identifiable, Codable, Equatable {
    nonisolated static let supportedExtensions: Set<String> = [
        "mp3", "aac", "m4a", "flac", "wav", "aiff", "aif"
    ]

    let id: UUID
    var url: URL
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var genre: String
    var bitrate: Int
    var sampleRate: Int
    var channels: Int

    /// For CUE-derived virtual tracks: start offset in the underlying audio file (seconds).
    var cueStart: TimeInterval?
    /// For CUE-derived virtual tracks: end offset in the underlying audio file (seconds, exclusive).
    /// `nil` means play to EOF.
    var cueEnd: TimeInterval?

    var smbURL: URL?

    var isCueVirtual: Bool { cueStart != nil }

    init(
        url: URL,
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval,
        genre: String = "",
        bitrate: Int = 0,
        sampleRate: Int = 0,
        channels: Int = 2,
        cueStart: TimeInterval? = nil,
        cueEnd: TimeInterval? = nil,
        smbURL: URL? = nil
    ) {
        self.id = UUID()
        self.url = url
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.genre = genre
        self.bitrate = bitrate
        self.sampleRate = sampleRate
        self.channels = channels
        self.cueStart = cueStart
        self.cueEnd = cueEnd
        self.smbURL = smbURL
    }

    var displayTitle: String {
        if artist.isEmpty || artist == "Unknown Artist" {
            return title
        }
        return "\(artist) - \(title)"
    }

    var formattedDuration: String {
        let totalSeconds = Int(duration)
        if isStream, totalSeconds == 0 { return "" }
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return "\(minutes):\(String(format: "%02d", seconds))"
    }

    var isStereo: Bool { channels >= 2 }
    
    var isStream: Bool {
        guard let scheme = url.scheme?.lowercased() else {
            return false
        }
        return scheme == "http" || scheme == "https"
    }

    @MainActor
    static func fromURL(_ url: URL) async -> Track {
        await Self.make(url: url, smbURL: nil)
    }

    /// - Parameter url: An `smb://` URL addressing a file on the share.
    ///
    /// Resolves the URL to its local `/Volumes` alias when possible —
    /// mounting the share first if needed — so metadata is read from the
    /// mounted share. The `smb://` URL is kept alongside the local alias
    /// as the track's canonical network address.
    ///
    /// - Note: The mount negotiation runs on a background thread, so it
    ///   can take several seconds when the server is slow.
    @MainActor
    static func fromSMB(_ url: URL) async -> Track {
        if let local = await Self.localAlias(for: url) {
            return await Self.make(url: local, smbURL: url)
        }

        // The share couldn't be mounted, so the smb URL stays the only
        // address of the track. There is no local alias to probe, and
        // AVFoundation doesn't open smb:// directly.
        return Track(
            url: url,
            title: url.deletingPathExtension().lastPathComponent,
            artist: "Unknown Artist",
            album: "",
            duration: 0,
            genre: "",
            bitrate: 0,
            sampleRate: 0,
            channels: 2,
            smbURL: url
        )
    }

    /// Probes an audio file at `url` with AVFoundation and returns the
    /// completed track record. Falling back to file-system metadata when
    /// probing fails.
    @MainActor
    private static func make(url: URL, smbURL: URL?) async -> Track {
        let asset = AVURLAsset(url: url)
        var title = url.deletingPathExtension().lastPathComponent
        var artist = "Unknown Artist"
        var album = ""
        var genre = ""
        var duration: TimeInterval = 0
        var bitrate = 0
        var sampleRate = 0
        var channels = 2

        do {
            let metadata = try await asset.load(.commonMetadata)
            let dur = try await asset.load(.duration)
            duration = dur.seconds.isFinite ? dur.seconds : 0

            for item in metadata {
                guard let key = item.commonKey else { continue }
                switch key {
                case .commonKeyTitle:
                    if let val = try await item.load(.stringValue), !val.isEmpty {
                        title = val
                    }
                case .commonKeyArtist:
                    if let val = try await item.load(.stringValue), !val.isEmpty {
                        artist = val
                    }
                case .commonKeyAlbumName:
                    if let val = try await item.load(.stringValue), !val.isEmpty {
                        album = val
                    }
                case .commonKeyType:
                    if let val = try await item.load(.stringValue), !val.isEmpty {
                        genre = val
                    }
                default:
                    break
                }
            }

            if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
                let descriptions = try await audioTrack.load(.formatDescriptions)
                if let desc = descriptions.first {
                    let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee
                    if let asbd = asbd {
                        sampleRate = Int(asbd.mSampleRate)
                        channels = Int(asbd.mChannelsPerFrame)
                    }
                }
                let estimatedRate = try await audioTrack.load(.estimatedDataRate)
                bitrate = Int(estimatedRate / 1000)
            }
        } catch {
            // Fallback: use filename as title
        }

        return Track(
            url: url,
            title: title,
            artist: artist,
            album: album,
            duration: duration,
            genre: genre,
            bitrate: bitrate,
            sampleRate: sampleRate,
            channels: channels,
            smbURL: smbURL
        )
    }

    /// Checks whether the share of `url` is mounted and returns its local
    /// `/Volumes` alias, mounting the share first when necessary.
    ///
    /// - Note: The check and the mount itself run on a background thread —
    ///   a mount negotiation with an unresponsive server can block for
    ///   the full TCP timeout, and that must never happen on the main
    ///   thread.
    @MainActor
    private static func localAlias(for url: URL) async -> URL? {
        await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: SMBMount.localURL(for: url))
            }
        }
    }
}
