import Foundation
import AppKit
import Combine
import UniformTypeIdentifiers

class PlaylistManager: ObservableObject {
    @Published var tracks: [Track] = []
    @Published var currentIndex: Int = -1
    @Published var searchQuery = ""

    private var cancellables = Set<AnyCancellable>()
    private weak var audioEngine: AudioEngine?
    private var lastFileFolderDirectory: URL? {
        get {
            let path = UserDefaults.standard.string(forKey: "lastFileFolderDirectory")
            return path.flatMap { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Music")
        }
        set {
            UserDefaults.standard.set(newValue?.path, forKey: "lastFileFolderDirectory")
        }
    }
    
    var autoPlay: Bool = false
    var autoPlayOnStartup: Bool = false
    
    @Published var isShuffle = false {
        didSet {
            playedInShuffle.removeAll()
            shuffleHistory.removeAll()
            if isShuffle, let t = currentTrack {
                playedInShuffle.insert(t.id)
                shuffleHistory.append(t.id)
            }
        }
    }
    private var playedInShuffle: Set<UUID> = []   // in dieser Runde schon gespielt
    private var shuffleHistory: [UUID] = []       // für „Previous“
    
    var currentTrack: Track? {
        guard currentIndex >= 0, currentIndex < tracks.count else { return nil }
        return tracks[currentIndex]
    }

    var filteredTracks: [Track] {
        guard !searchQuery.isEmpty else { return tracks }
        let query = searchQuery.lowercased()
        return tracks.filter {
            $0.title.lowercased().contains(query) ||
            $0.artist.lowercased().contains(query)
        }
    }

    var totalDuration: TimeInterval {
        tracks.reduce(0) { $0 + $1.duration }
    }

    var formattedTotalDuration: String {
        let total = Int(totalDuration)
        if total == 0 { return "" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return "\(hours):\(String(format: "%02d", minutes)):\(String(format: "%02d", seconds))"
        }
        return "\(minutes):\(String(format: "%02d", seconds))"
    }

    /// H:MM (or MM if under an hour). Used in the playlist footer LCD where
    /// the full HH:MM:SS form won't fit alongside the track count.
    var formattedTotalDurationCompact: String {
        let total = Int(totalDuration)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 {
            return "\(hours):\(String(format: "%02d", minutes))"
        }
        return "\(minutes)"
    }

    init() {
        NotificationCenter.default.publisher(for: .trackDidFinish)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let chained = (note.userInfo?[AudioEngine.gaplessChainedKey] as? Bool) ?? false
                self?.advanceToNext(engineChained: chained)
            }
            .store(in: &cancellables)
    }

    func setAudioEngine(_ engine: AudioEngine) {
        self.audioEngine = engine
    }

    // MARK: - Track Management
    enum FileFilter {
        case all
        case lists
    }
    
    /// This is the only load function for all buttons and menu items
    /// The List Button lets only load playlist, every other button oder menu item allowas files, folders and lists
    func openFileFolderList(_ filter: FileFilter = .all) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        
        let baseTypes: [UTType] = [
            .folder,
            .audio, .mp3, .mpeg4Audio, .wav, .aiff
        ].compactMap { $0 }

        let listTypes: [UTType] = [
            UTType(filenameExtension: "m3u"),
            UTType(filenameExtension: "m3u8"),
            UTType(filenameExtension: "pls")
        ].compactMap { $0 }

        panel.allowedContentTypes = switch filter {
            case .all:   baseTypes + listTypes
            case .lists: listTypes
        }
        
        panel.directoryURL = lastFileFolderDirectory
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            
            if let lastURL = panel.urls.last {
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: lastURL.path, isDirectory: &isDir)
                self?.lastFileFolderDirectory = isDir.boolValue ? lastURL : lastURL.deletingLastPathComponent()
            }
            
            Task { @MainActor in
                for url in panel.urls {
                    let ext = url.pathExtension.lowercased()
                    var isDir: ObjCBool = false
                    FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                    if isDir.boolValue {
                        await self?.addFolder(url)
                        debugLog("addFolder")
                    } else {
                        if ext == "m3u" || ext == "m3u8" || ext == "pls" {
                            let clear = filter == .lists // clear playlist if called vai list button in playlist window
                            await self?.addM3U(url: url, clear: clear)
                            debugLog("addM3U")
                        } else {
                            await self?.addURLs([url])
                            debugLog("addURLs")
                        }
                    }
                }
            }
        }
    }
    
    func addTracks(_ newTracks: [Track]) {
        var oldCount = tracks.count
        let oldIndex = currentIndex
        if !newTracks.isEmpty, autoPlay, autoPlayOnStartup {
            // there are tracks on opening the app (app open or d&d on app icon, so autoplay them if reqested
            clearPlaylist()
            oldCount = 0
        }
        autoPlayOnStartup = false // app already has open, autoplay has been checked, so mark autPlayOnStartup as false
        tracks.append(contentsOf: newTracks)
        if oldCount == 0 {
            currentIndex = 0
            if autoPlay { playTrack(at: 0) }
        } else {
            currentIndex = oldIndex
        }
    }

    func addURLs(_ urls: [URL]) async {
        var newTracks: [Track] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard Track.supportedExtensions.contains(ext) else { continue }

            if ext == "flac" {
                // External sibling .cue wins — it's the more explicit user action.
                // Resolve into the local batch (not straight into `tracks`) so a
                // mixed batch keeps its input order.
                let siblingCue = url.deletingPathExtension().appendingPathExtension("cue")
                if FileManager.default.fileExists(atPath: siblingCue.path) {
                    do {
                        let sheet = try CueSheetParser.parse(url: siblingCue)
                        let resolved = try await CueResolver.resolveTracks(
                            cue: sheet, cueDirectory: siblingCue.deletingLastPathComponent()
                        )
                        newTracks.append(contentsOf: resolved)
                        continue
                    } catch {
                        debugLog("🟡 sibling .cue failed (\(error)), falling through")
                    }
                }
                // Embedded CUESHEET.
                if let cueText = (try? FlacCueExtractor.extractCueSheet(from: url)) ?? nil,
                   let cueData = cueText.data(using: .utf8) {
                    do {
                        let sheet = try CueSheetParser.parse(cueData)
                        let resolved = try await CueResolver.resolveTracks(
                            cue: sheet, cueDirectory: url.deletingLastPathComponent()
                        )
                        newTracks.append(contentsOf: resolved)
                        continue
                    } catch {
                        debugLog("🟡 embedded CUESHEET unusable (\(error)), falling through")
                    }
                }
            }

            let track = await Track.fromURL(url)
            newTracks.append(track)
        }
        addTracks(newTracks)
    }

    func addFolder(_ folderURL: URL) async {
        let urls = collectAudioURLs(in: folderURL)
        await addURLs(urls)
    }

    struct M3UImportSummary: Equatable {
        let imported: Int
        let missing: Int
    }

    struct LibraryImportSummary: Equatable {
        let imported: Int
        let skippedStreamingOnly: Int
        let skippedMissing: Int
    }

    /// Convert a set of tracks from a Music.app library snapshot into McAmp
    /// tracks and append (or replace) the playlist. Streaming-only items (no
    /// local file) and items whose file has been removed are counted for the
    /// summary alert but not added. Skips the usual `Track.fromURL` asset
    /// parse — metadata comes from the library snapshot directly, so
    /// importing thousands of tracks stays fast.
    @discardableResult
    func importMusicLibraryTracks(
        _ sourceTracks: [ITunesTrack],
        replaceCurrent: Bool
    ) -> LibraryImportSummary {
        var newTracks: [Track] = []
        var streamingOnly = 0
        var missing = 0
        for t in sourceTracks {
            guard let location = t.location, location.isFileURL else {
                streamingOnly += 1
                continue
            }
            if !FileManager.default.fileExists(atPath: location.path) {
                missing += 1
                continue
            }
            let track = Track(
                url: location,
                title: t.name,
                artist: t.artist.isEmpty ? "Unknown Artist" : t.artist,
                album: t.album,
                duration: t.duration,
                genre: t.genre
            )
            newTracks.append(track)
        }
        if replaceCurrent {
            clearPlaylist()
        }
        addTracks(newTracks)
        return LibraryImportSummary(
            imported: newTracks.count,
            skippedStreamingOnly: streamingOnly,
            skippedMissing: missing
        )
    }

    /// Parse an M3U/M3U8 playlist and append tracks whose files exist to the current
    /// playlist. Missing files are counted so callers can surface a warning; they are
    /// not added as placeholder tracks (the task spec prescribes greying-out on
    /// reload, not on initial import).

    // helper for addM3U
    private func m3uTracks(from entries: [M3UEntry]) async -> ( tracks: [Track], missing: Int) {
        var result: [Track] = []
        var missing = 0
        for entry in entries {
            switch entry.url.scheme?.lowercased() {
            case "http", "https":
                result.append(
                    Track(
                        url: entry.url,
                        title:
                            entry.title ??
                            entry.url.host ??
                            "LIVE Internet Radio",
                        artist: "",
                        album: "",
                        duration: entry.duration ?? 0,
                        genre: "Radio",
                        bitrate: 0,
                        sampleRate: 0,
                        channels: 2
                    )
                )
            case "smb":
                result.append(await Track.fromSMB(entry.url))
            default:
                guard FileManager.default.fileExists(atPath: entry.url.path)
                else {
                    missing += 1
                    continue
                }
                result.append(await Track.fromURL(entry.url))
            }
        }
        return (result, missing)
    }
    
    
    @discardableResult
    func addM3U(url: URL, clear: Bool = false) async -> M3UImportSummary {
        var present: [Track] = []
        var missing = 0
        guard let entries = try? M3UParser.parse(url: url) else {
            return M3UImportSummary(imported: 0, missing: 0)
        }
        
        (present, missing) = await m3uTracks(from: entries)
        
        if clear {
            clearPlaylist()
        }
        addTracks(present)
        return M3UImportSummary(imported: present.count, missing: missing)
    }
    
    private func collectAudioURLs(in folderURL: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var urls: [URL] = []
        for case let fileURL as URL in enumerator {
            let ext = fileURL.pathExtension.lowercased()
            if Track.supportedExtensions.contains(ext) {
                urls.append(fileURL)
            }
        }
        urls.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        return urls
    }

    func removeTrack(at index: Int) {
        guard index >= 0, index < tracks.count else { return }
        let removingCurrent = index == currentIndex
        let wasPlaying = removingCurrent && (audioEngine?.isPlaying ?? false)
        tracks.remove(at: index)
        if index < currentIndex {
            currentIndex -= 1
        } else if removingCurrent {
            if wasPlaying {
                // Don't leave the engine playing a track that's gone from the
                // list (highlight, Now Playing and auto-advance all desync) —
                // move on to the track that slid into the slot, or stop.
                if index < tracks.count {
                    playTrack(at: index)
                } else if !tracks.isEmpty, audioEngine?.repeatMode == .playlist {
                    playTrack(at: 0)
                } else {
                    audioEngine?.stop()
                    currentIndex = min(index, tracks.count - 1)
                }
            } else {
                currentIndex = min(currentIndex, tracks.count - 1)
            }
        }
    }

    func moveTracks(from sourceIndexes: IndexSet, to destinationIndex: Int) {
        guard !sourceIndexes.isEmpty else { return }

        let currentTrack = currentIndex >= 0 && currentIndex < tracks.count ? tracks[currentIndex] : nil

        // Collect tracks to move
        let movedTracks = sourceIndexes.map { tracks[$0] }

        // Calculate destination adjustment for indexes before destination
        let countBefore = sourceIndexes.filter { $0 < destinationIndex }.count
        let adjustedDestination = destinationIndex - countBefore

        // Remove from original positions (reverse order to preserve indexes)
        for index in sourceIndexes.reversed() {
            tracks.remove(at: index)
        }

        // Insert at destination
        for (offset, track) in movedTracks.enumerated() {
            tracks.insert(track, at: adjustedDestination + offset)
        }

        // Restore currentIndex to follow the playing track
        if let currentTrack {
            currentIndex = tracks.firstIndex(where: { $0.id == currentTrack.id }) ?? -1
        }
    }

    func clearPlaylist() {
        // An orphaned playing track would otherwise finish into a dead state
        // (no reschedule), leaving play() a silent no-op afterwards.
        if audioEngine?.isPlaying == true {
            audioEngine?.stop()
        }
        tracks.removeAll()
        currentIndex = -1
        playedInShuffle.removeAll()
        shuffleHistory.removeAll()
    }

    // MARK: - Playback Navigation
    func playTrack(at index: Int) {
        guard index >= 0, index < tracks.count else {
            debugLog("⚡ invalid index \(index), tracks.count=\(tracks.count)")
            return
        }
        currentIndex = index
        let track = tracks[index]
        if isShuffle {
            playedInShuffle.insert(track.id)
            if shuffleHistory.last != track.id { shuffleHistory.append(track.id) }
        }
        debugLog("⚡ at: \(index)) — \(track.url)")
        audioEngine?.load(url: track.url, play: true, startTime: track.cueStart, endTime: track.cueEnd)
        prepareGaplessChain(after: index)
    }

    /// If the *next* track in the playlist is on the same underlying audio file as the
    /// one just started, schedule it back-to-back on the engine so the handoff is
    /// sample-accurate.
    private func prepareGaplessChain(after index: Int) {
        guard !isShuffle, index + 1 < tracks.count else { return }
        let cur = tracks[index]
        let next = tracks[index + 1]
        guard cur.isCueVirtual, next.isCueVirtual, cur.url == next.url else { return }
        guard let start = next.cueStart else { return }
        _ = audioEngine?.chainNextSegment(url: next.url, startTime: start, endTime: next.cueEnd)
    }

    /// Index des nächsten Tracks (Shuffle oder linear). nil = Ende der Liste.
    private func nextIndexToPlay() -> Int? {
        if isShuffle { return nextShuffleIndex() }
        let next = currentIndex + 1
        if next < tracks.count { return next }
        return audioEngine?.repeatMode == .playlist ? 0 : nil
    }

    private func nextShuffleIndex() -> Int? {
        var candidates = tracks.indices.filter { !playedInShuffle.contains(tracks[$0].id) }
        if candidates.isEmpty {
            // Alle gespielt: nur bei Repeat-Playlist eine neue Runde starten
            guard audioEngine?.repeatMode == .playlist else { return nil }
            playedInShuffle.removeAll()
            candidates = tracks.indices.filter { $0 != currentIndex }
            if candidates.isEmpty { return currentIndex >= 0 ? currentIndex : 0 }
        }
        return candidates.randomElement()
    }
    
    // MARK: - CUE sheets

    /// Load a .cue sheet, resolve its virtual tracks, and append them to the playlist.
    /// Throws if the cue can't be parsed or the referenced audio file is missing.
    @MainActor
    func addCueSheet(url: URL) async throws {
        let sheet = try CueSheetParser.parse(url: url)
        let resolved = try await CueResolver.resolveTracks(
            cue: sheet, cueDirectory: url.deletingLastPathComponent()
        )
        addTracks(resolved)
    }

    func playNext() {
        guard !tracks.isEmpty else { return }
        if let next = nextIndexToPlay() {
            playTrack(at: next)
        } else {
            audioEngine?.stop()
        }
    }

    func playPrevious() {
        guard !tracks.isEmpty else { return }

        if let engine = audioEngine, engine.currentTime > 3.0 {
            engine.seek(to: 0)
            return
        }

        if isShuffle {
            shuffleHistory.removeLast(shuffleHistory.isEmpty ? 0 : 1)   // aktuellen Track verwerfen
            while let id = shuffleHistory.last {
                if let i = tracks.firstIndex(where: { $0.id == id }) {
                    playTrack(at: i)
                    return
                }
                shuffleHistory.removeLast()   // Track wurde inzwischen gelöscht
            }
        }
        
        let prevIndex = currentIndex - 1
        if prevIndex < 0 {
            playTrack(at: tracks.count - 1)
        } else {
            playTrack(at: prevIndex)
        }
    }

    // MARK: - Sorting (MISC menu)
    /// Case-insensitive sort by track title. Preserves currentIndex → playing track.
    func sortByTitle() {
        sortTracks { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    /// Sort by URL.lastPathComponent (filename only), localized case-insensitive.
    func sortByFilename() {
        sortTracks { $0.url.lastPathComponent.localizedCaseInsensitiveCompare($1.url.lastPathComponent) == .orderedAscending }
    }

    /// Sort by full URL.path, localized case-insensitive.
    func sortByPath() {
        sortTracks { $0.url.path.localizedCaseInsensitiveCompare($1.url.path) == .orderedAscending }
    }

    /// Reverse the current list order.
    func reverseList() {
        sortTracks(using: nil, reverse: true)
    }

    private func sortTracks(using predicate: ((Track, Track) -> Bool)? = nil, reverse: Bool = false) {
        let current = currentIndex >= 0 && currentIndex < tracks.count ? tracks[currentIndex] : nil
        if let predicate {
            tracks.sort(by: predicate)
        }
        if reverse {
            tracks.reverse()
        }
        if let current {
            currentIndex = tracks.firstIndex(where: { $0.id == current.id }) ?? -1
        }
    }

    func shuffleTracks() {
        guard tracks.count > 1 else { return }
        let currentTrack = currentIndex >= 0 && currentIndex < tracks.count ? tracks[currentIndex] : nil
        tracks.shuffle()
        if let currentTrack {
            // Match by id, not URL — cue virtual tracks and duplicate entries
            // share URLs, and grabbing the first same-URL entry desyncs
            // auto-advance from the actually playing instance.
            currentIndex = tracks.firstIndex(where: { $0.id == currentTrack.id }) ?? -1
        }
        tracks.swapAt(currentIndex, 0) // set current track at top of the list, so that all shuffled tracks could be played
        currentIndex = 0
    }

    // MARK: - Saved Playlists
    
    /// Re-reads the SMB tracks of a saved playlist, then adds the result via
    /// the normal `addTracks` (autoplay / currentIndex logic unchanged).
    func addSavedTracks(_ saved: [Track]) async {
        var loaded: [Track] = []
        loaded.reserveCapacity(saved.count)
        for track in saved {
            loaded.append(await Self.reloaded(track))
        }
        addTracks(loaded)
    }

    private static func reloaded(_ track: Track) async -> Track {
        // Local files and radio streams: keep the saved entry (tags, radio title, CUE data).
        guard let smb = track.smbURL else { return track }

        // Mounts the share when needed and reads the tags. After the first failed
        // mount, further tracks of the same share fail fast (SMBMount failure memory).
        let fresh = await Track.fromSMB(smb)

        // Mount failed: fromSMB returned a placeholder with the smb:// URL.
        // Keep the saved entry so good metadata isn't overwritten.
        guard fresh.url.isFileURL else { return track }

        // CUE track: the probe describes the whole album file, so only take over the path.
        if track.isCueVirtual {
            var updated = track
            updated.url = fresh.url
            return updated
        }
        return fresh
    }

    func loadPlaylist(from fileURL: URL) async {
        guard let data = try? Data(contentsOf: fileURL),
              let paths = try? JSONDecoder().decode([String].self, from: data) else { return }
        clearPlaylist()
        let urls = paths.map { URL(fileURLWithPath: $0) }
        await addURLs(urls)
    }

    /// Write the current playlist as an M3U file (one track URL/path per line).
    func savePlaylistM3U(to fileURL: URL) {
        var lines: [String] = ["#EXTM3U"]
        for track in tracks {
            lines.append("#EXTINF:\(Int(track.duration.rounded())),\(track.displayTitle)")
            if track.isStream {
                lines.append(track.url.absoluteString)
            } else if let smb = track.smbURL ?? SMBMount.smbURL(forLocalFile: track.url) {
                lines.append(smb.absoluteString)       // smb://host/share/path, percent-encoded
            } else {
                lines.append(track.url.path)
            }
        }
        let text = lines.joined(separator: "\n") + "\n"
        try? text.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    private func resolvePLSEntry(_ entry: String, baseDir: URL) -> URL {
        if let url = URL(string: entry), url.scheme != nil { return url }
        if entry.hasPrefix("/") { return URL(fileURLWithPath: entry) }
        return baseDir.appendingPathComponent(entry)
    }

    /// Decides whether auto-advance may simply promote `currentIndex` because
    /// the engine is already playing the next track via a queued gapless
    /// segment. `engineChained` comes from the engine's `.trackDidFinish`
    /// userInfo — track properties alone aren't enough, because a seek (or
    /// repeat-one) drops the queued segment from the player node.
    static func shouldPromoteChain(prev: Track?, next: Track, engineChained: Bool) -> Bool {
        guard engineChained, let prev else { return false }
        return prev.isCueVirtual && next.isCueVirtual && prev.url == next.url
    }

    // MARK: - Private
    private func advanceToNext(engineChained: Bool = false) {
        debugLog("⚡ repeatMode=\(String(describing: audioEngine?.repeatMode)), chained=\(engineChained)")
        guard audioEngine?.repeatMode != .track else { return }
        guard !tracks.isEmpty else { return }

        guard let nextIndex = nextIndexToPlay() else {
            audioEngine?.stop()
            return
        }

        // If a gapless chain is in flight the engine has already started the
        // next segment — just promote currentIndex and prepare the segment
        // *after* it. Otherwise (including same-file cue neighbors after a
        // seek dropped the queued segment) start the next track for real.
        let prev = currentIndex >= 0 && currentIndex < tracks.count ? tracks[currentIndex] : nil
        let next = tracks[nextIndex]
        if Self.shouldPromoteChain(prev: prev, next: next, engineChained: engineChained) {
            currentIndex = nextIndex
            prepareGaplessChain(after: nextIndex)
            return
        }
        playTrack(at: nextIndex)
    }

}
