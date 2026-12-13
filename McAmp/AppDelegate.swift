import Cocoa
import UniformTypeIdentifiers

@main
class AppDelegate: NSObject, NSApplicationDelegate {
    var audioEngine: AudioEngine!
    var playlistManager: PlaylistManager!
    var stateManager: StateManager!
    var mainWindow: MainWindow!
    var statusItem: NSStatusItem!
    var hotKeyManager: HotKeyManager!
    private var jumpToFileWindow: JumpToFileWindow?
    private var jumpToFileMonitor: Any?
    private var lastSkinDirectory: URL? {
        get {
            let path = UserDefaults.standard.string(forKey: "lastSkinDirectory")
            return path.flatMap { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/McAmp Skins")
        }
        set {
            UserDefaults.standard.set(newValue?.path, forKey: "lastSkinDirectory")
        }
    }
    
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    private func loadStartupSkin(_ appState: AppState) {
        let bundledURL = Bundle.main.url(forResource: "base-2.91",withExtension: "wsz")!

        // Try previously selected skin first.
        if let path = appState.skinPath, FileManager.default.fileExists(atPath: path) {
            do {
                try SkinManager.shared.loadSkinSync(
                    from: URL(fileURLWithPath: path)
                )
                return
            } catch {
                print("Failed to load saved skin: \(error)")
            }
        }
        // Fall back to bundled default skin.
        do {
            try SkinManager.shared.loadSkinSync(from: bundledURL)
        } catch {
            fatalError("Failed to load bundled default skin: \(error)")
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        stateManager = StateManager()
        let appState = stateManager.loadAppState()
        
        loadStartupSkin(appState)
        
        audioEngine = AudioEngine()
        playlistManager = PlaylistManager()
        playlistManager.setAudioEngine(audioEngine)

        // Restore state
        audioEngine.volume = appState.volume
        audioEngine.balance = appState.balance
        audioEngine.repeatMode = RepeatMode(rawValue: appState.repeatMode) ?? .off
        audioEngine.eqEnabled = appState.eqEnabled


        let eqState = stateManager.loadEQState()
        audioEngine.setAllEQBands(eqState.bands)
        audioEngine.setPreamp(gain: eqState.preampGain)

        let savedTracks = stateManager.loadSavedPlaylist()
        if !savedTracks.isEmpty {
            Task {
                await playlistManager.addSavedTracks(savedTracks)
                let i = appState.lastTrackIndex
                if i >= 0, i < playlistManager.tracks.count {
                    playlistManager.currentIndex = i
                    audioEngine.load(url: playlistManager.tracks[i].url)
                }
            }
        }

        playlistManager.autoPlay = appState.autoPlay
        if playlistManager.autoPlay { playlistManager.autoPlayOnStartup = true } // clear playlist if autoplay
        
        WinampTheme.scale = appState.scale
        
        // Create window
        mainWindow = MainWindow()
        mainWindow.bindToModels(audioEngine: audioEngine, playlistManager: playlistManager)
        mainWindow.showEqualizer = appState.showEqualizer
        mainWindow.showPlaylist = appState.showPlaylist
        mainWindow.alwaysOnTop = appState.alwaysOnTop
        mainWindow.equalizerView.autoMode = eqState.autoMode

        // Prefer the complete saved docking layout; fall back to legacy position.
        let restoredDockLayout = appState.dockLayout.map {
            mainWindow.restoreDockLayout($0)
        } ?? false
        if !restoredDockLayout {
            mainWindow.setFrameOrigin( NSPoint(x: appState.windowX, y: appState.windowY))
            if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(mainWindow.frame) }) {
                mainWindow.center()
            }
        }

        mainWindow.makeKeyAndOrderFront(nil)
        mainWindow.applyRegionMaskFromCurrentSkin()

        // Start observing for auto-save
        stateManager.observe(audioEngine: audioEngine, playlistManager: playlistManager)

        // Setup menu bar
        setupMainMenu()

        // Setup system tray
        setupStatusItem()

        // Setup media key handling and Now Playing info
        hotKeyManager = HotKeyManager(audioEngine: audioEngine, playlistManager: playlistManager)

        installJumpToFileShortcut()

        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard mainWindow != nil else { return }
        stateManager.saveWindowState(
            x: mainWindow.frame.origin.x,
            y: mainWindow.frame.origin.y,
            showEQ: mainWindow.showEqualizer,
            showPlaylist: mainWindow.showPlaylist,
            alwaysOnTop: mainWindow.alwaysOnTop,
            autoPlay: playlistManager.autoPlay,
            audioEngine: audioEngine,
            playlistManager: playlistManager,
            dockLayout: mainWindow.captureDockLayout()
        )
        stateManager.saveEQState(audioEngine: audioEngine, autoMode: mainWindow.equalizerView.autoMode)
        stateManager.savePlaylist(playlistManager: playlistManager)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { await handleOpenURLs(urls) }
    }

    /// Route incoming URLs. `.wsz` files are applied as skins. `.cue` files
    /// expand into virtual tracks via `PlaylistManager.addCueSheet`.
    /// `.m3u`/`.m3u8` playlists are appended via `PlaylistManager.addM3U`,
    /// with a summary alert if any referenced files are missing. Folders are
    /// recursively scanned. Everything else falls through to `addURLs`.
    /// This method is the single routing entry point — both
    /// `application(_:open:)` and drag-drop go through here.
    @MainActor
    func handleOpenURLs(_ urls: [URL]) async {
        var passthrough: [URL] = []
        var totalMissing = 0
        for url in urls {
            let ext = url.pathExtension.lowercased()
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if exists && isDir.boolValue {
                await playlistManager.addFolder(url)
                continue
            }
            switch ext {
            case "wsz":
                await applySkin(from: url)
            case "cue":
                do {
                    try await playlistManager.addCueSheet(url: url)
                } catch {
                    presentError(error, context: "Opening \(url.lastPathComponent)")
                }
            case "m3u", "m3u8", "pls":
                let summary = await playlistManager.addM3U(url: url)
                totalMissing += summary.missing
            default:
                passthrough.append(url)
            }
        }
        if !passthrough.isEmpty {
            await playlistManager.addURLs(passthrough)
        }
        if totalMissing > 0 {
            presentMissingFilesNotice(count: totalMissing)
        }
    }

    @MainActor
    private func presentMissingFilesNotice(count: Int) {
        let alert = NSAlert()
        alert.messageText = "Some tracks couldn't be found"
        alert.informativeText = count == 1
            ? "1 entry in the playlist points to a file that no longer exists on disk."
            : "\(count) entries in the playlist point to files that no longer exist on disk."
        alert.alertStyle = .warning
        alert.runModal()
    }

    private func presentError(_ error: Error, context: String) {
        let alert = NSAlert()
        alert.messageText = context
        alert.informativeText = (error as NSError).localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }

    // MARK: - Main Menu

    /// Captured state values consumed by the menu factory. Both the menu bar
    /// (built once at launch) and the title-bar corner popup (rebuilt on every
    /// click) call the same factory with the current state, so the two menus
    /// can never drift apart in structure or contents.
    struct AppMenuState {
        var alwaysOnTop: Bool
        // var doubleSize: Bool
        var scaling: CGFloat
        var autoPlay: Bool
        var eqVisible: Bool
        var playlistVisible: Bool
    }

    /// Result of building one set of menu items. Callers wrap these into the
    /// appropriate container (top-level submenus for the menu bar; one flat
    /// popup for the corner click).
    struct AppMenuItems {
        let app: [NSMenuItem]
        let file: [NSMenuItem]
        let edit: [NSMenuItem]
        let controls: [NSMenuItem]
        let view: [NSMenuItem]
        let quit: [NSMenuItem]
    }

    /// Single source of truth for application menu structure. Items use
    /// `target = nil` so they dispatch through the responder chain — this
    /// works for both the main menu bar and the title-bar popup, and reaches
    /// AppDelegate via NSApp.delegate.
    static func buildAppMenuItems(state: AppMenuState) -> AppMenuItems {
        func item(_ title: String, _ action: Selector, _ keyEquivalent: String) -> NSMenuItem {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
            return mi
        }

        // App
        let about = item("About McAmp", #selector(showAboutPanel), "")
        let hide = item("Hide McAmp", #selector(NSApplication.hide(_:)), "h")
        let quit = item("Quit McAmp", #selector(NSApplication.terminate(_:)), "q")

        // File
        let openFile = item("Open…", #selector(openFileAction), "o")
        let newList = item("New List", #selector(newListAction), "n")
        let loadList = item("Load List…", #selector(loadListAction), "l")
        let saveList = item("SaveList…", #selector(saveListAction), "")
        let importMusic = item("Import from Music Library…", #selector(importFromMusicLibraryAction), "")

        // Edit (just Select All — routed to NSTableView via responder chain)
        let selectAll = item("Select All", #selector(NSResponder.selectAll(_:)), "a")

        // Controls
        // No bare-Space key equivalent here: a modifier-less menu key equivalent
        // is matched before keyDown reaches the field editor, stealing Space
        // from every text field (playlist search, Jump-to-File). Space playback
        // toggling lives in MainWindow.keyDown, which only fires when no text
        // field consumed the key.
        let playPause = item("Play/Pause", #selector(togglePlayPause), "")
        let stop = item("Stop", #selector(stopAction), ".")
        let next = item("Next", #selector(nextAction), String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)))
        next.keyEquivalentModifierMask = [.command]
        let prev = item("Previous", #selector(prevAction), String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)))
        prev.keyEquivalentModifierMask = [.command]
        let repeat_ = item("Repeat", #selector(toggleRepeat), "r")
        let shuffle = item("Shuffle", #selector(toggleShuffle), "s")
        let jump = item("Jump to File…", #selector(presentJumpToFileWindow), "j")
        jump.keyEquivalentModifierMask = [.command]

        // View
        let showPlayer = item("Show Player", #selector(showPlayerAction), "1")
        let showEQ = item("Show Equalizer", #selector(toggleEQ), "2")
        showEQ.state = state.eqVisible ? .on : .off
        let showPL = item("Show Playlist", #selector(togglePL), "3")
        showPL.state = state.playlistVisible ? .on : .off
        let alwaysOnTop = item("Always on Top", #selector(toggleAlwaysOnTop), "t")
        alwaysOnTop.keyEquivalentModifierMask = [.command, .shift]
        alwaysOnTop.state = state.alwaysOnTop ? .on : .off
        
        let scalingValues: [(name: String, scale: CGFloat)] = [("Tiny", 1.0), ("Small", 1.3), ("Standard", 1.4), ("Medium", 1.5), ("Large", 2.0)]
        let scalingItem = NSMenuItem(title: "Scaling...", action: nil, keyEquivalent: "")
        let scalingSubMenu = NSMenu(title: "Scaling")
        for (name, scale) in scalingValues {
            let mi = item(String(format: "%.1f - %@", scale, name), #selector(setScaling(_:)), "")
            mi.representedObject = scale
            mi.state = abs(WinampTheme.scale - scale) < 0.001 ? .on : .off
            scalingSubMenu.addItem(mi)
        }
        scalingItem.submenu = scalingSubMenu

        let autoPlay = item("AutoPlay", #selector(toggleAutoPlay), "")
        autoPlay.state = state.autoPlay ? .on : .off
        let loadSkin = item("Load Skin…", #selector(loadSkinAction), "S")
        loadSkin.keyEquivalentModifierMask = [.command, .shift]

        return AppMenuItems(
            app: [about, .separator()],
            file: [openFile, importMusic, .separator(),
                   newList, loadList, saveList, .separator(),
                   loadSkin],
            edit: [selectAll],
            controls: [playPause, stop, next, prev, .separator(),
                       repeat_, shuffle, autoPlay, .separator(), jump],
            view: [showPlayer, showEQ, showPL, .separator(),
                   alwaysOnTop, scalingItem],
            quit: [hide, quit]
        )
    }

    private func currentMenuState() -> AppMenuState {
        AppMenuState(
            alwaysOnTop: mainWindow?.alwaysOnTop ?? false,
            scaling: WinampTheme.scale,
            autoPlay: playlistManager?.autoPlay ?? false,
            eqVisible: mainWindow?.showEqualizer ?? false,
            playlistVisible: mainWindow?.showPlaylist ?? false
        )
    }

    /// Build a fresh popup menu from the shared factory. Called by
    /// `MainPlayerView.showWindowMenu()` for the title-bar corner click.
    func buildCornerPopupMenu() -> NSMenu {
        let items = AppDelegate.buildAppMenuItems(state: currentMenuState())
        let menu = NSMenu()
        let groups: [[NSMenuItem]] = [
            items.app, items.file, items.edit, items.controls, items.view, items.quit
        ]
        for (i, group) in groups.enumerated() {
            if i > 0 { menu.addItem(.separator()) }
            group.forEach { menu.addItem($0) }
        }
        return menu
    }

    private func setupMainMenu() {
        let items = AppDelegate.buildAppMenuItems(state: currentMenuState())

        let mainMenu = NSMenu()
        // The menu bar shows each top-level submenu's title (the app menu is
        // always shown as the app name), so the submenus must be titled —
        // an untitled NSMenu() renders as "NSMenuItem".
        let groups: [(String, [NSMenuItem])] = [
            ("McAmp", items.app + items.quit), ("File", items.file), ("Edit", items.edit),
            ("Controls", items.controls), ("View", items.view)
        ]
        for (title, group) in groups {
            let submenu = NSMenu(title: title)
            group.forEach { submenu.addItem($0) }
            let top = NSMenuItem()
            top.submenu = submenu
            mainMenu.addItem(top)
        }
        NSApp.mainMenu = mainMenu
    }

    // MARK: - Menu Actions
    @objc func showAboutPanel() {
        let credits = NSMutableAttributedString()
        let body: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.labelColor
        ]
        credits.append(NSAttributedString(
            string: "A modern macOS media player inspired by the classic Winamp experience.\n\n",
            attributes: body
        ))
        credits.append(NSAttributedString(string: "Built with Swift\n\n", attributes: body))
        let linkAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .link: URL(string: "https://github.com/lisanet/McAmp") as Any,
            .foregroundColor: NSColor.linkColor
        ]
        credits.append(NSAttributedString(string: "GitHub: https://github.com/lisanet/McAmp",
                                          attributes: linkAttrs))

        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "McAmp",
            .applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            .version: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            .credits: credits,
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): "© 2026 - MIT License\nValerii Bakalenko\nSimone Karin Lehmann"
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openFileAction() {
        playlistManager.openFileFolderList()
    }

    private var importMusicController: ImportMusicLibraryWindowController?

    @objc private func importFromMusicLibraryAction() {
        guard let mainWindow = mainWindow else { return }
        // The menu stays enabled while the sheet is up; a second invocation
        // would drop the only strong reference to the presented controller,
        // leaving a dead sheet that can never be dismissed.
        guard importMusicController == nil else { return }
        let controller = ImportMusicLibraryWindowController()
        importMusicController = controller
        controller.onCancel = { [weak self, weak mainWindow] in
            guard let self, let sheet = self.importMusicController?.window else { return }
            mainWindow?.endSheet(sheet)
            self.importMusicController = nil
        }
        controller.onImport = { [weak self, weak mainWindow] sources, destination in
            guard let self else { return }
            let replace = (destination == .newPlaylist)
            let summary = self.playlistManager.importMusicLibraryTracks(
                sources, replaceCurrent: replace
            )
            if let sheet = self.importMusicController?.window {
                mainWindow?.endSheet(sheet)
            }
            self.importMusicController = nil
            self.presentImportSummary(summary)
        }
        if let sheetWindow = controller.window {
            mainWindow.beginSheet(sheetWindow) { _ in }
        }
        controller.beginLoading()
    }

    @MainActor
    private func presentImportSummary(_ summary: PlaylistManager.LibraryImportSummary) {
        let alert = NSAlert()
        alert.messageText = summary.imported == 1
            ? "Imported 1 track."
            : "Imported \(summary.imported) tracks."
        var lines: [String] = []
        if summary.skippedStreamingOnly > 0 {
            lines.append("Skipped \(summary.skippedStreamingOnly) streaming-only \(summary.skippedStreamingOnly == 1 ? "track" : "tracks").")
        }
        if summary.skippedMissing > 0 {
            lines.append("Skipped \(summary.skippedMissing) \(summary.skippedMissing == 1 ? "track" : "tracks") whose file was missing.")
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.alertStyle = .informational
        alert.runModal()
    }

    @objc private func newListAction() { mainWindow.playlistView.listOptsNew() }
    @objc private func loadListAction() { mainWindow.playlistView.listOptsLoad() }
    @objc private func saveListAction() { mainWindow.playlistView.listOptsSave() }

    @objc func togglePlayPause() {
        if !audioEngine.isPlaying && audioEngine.currentTime == 0 && audioEngine.duration == 0,
           playlistManager.currentTrack != nil {
            // playTrack honors CUE segment bounds (a bare loadAndPlay(url:)
            // would play the whole album file) and re-arms gapless chaining.
            playlistManager.playTrack(at: playlistManager.currentIndex)
        } else {
            audioEngine.togglePlayPause()
        }
    }
    @objc private func stopAction() { audioEngine.stop() }
    @objc private func nextAction() { playlistManager.playNext() }
    @objc private func prevAction() { playlistManager.playPrevious() }

    @objc private func toggleRepeat() {
        let next = RepeatMode(rawValue: (audioEngine.repeatMode.rawValue + 1) % 3) ?? .off
        audioEngine.repeatMode = next
    }

    @objc private func toggleShuffle() { playlistManager.isShuffle.toggle() }

    @objc private func showPlayerAction() {
        mainWindow.bringAllWindowsToFront(prioritizing: mainWindow)
        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func toggleEQ() { mainWindow.showEqualizer.toggle() }
    @objc private func togglePL() { mainWindow.showPlaylist.toggle() }

    @objc private func toggleAlwaysOnTop() {
        mainWindow.alwaysOnTop.toggle()

        var state = stateManager.loadAppState()
        state.alwaysOnTop = mainWindow.alwaysOnTop
        stateManager.saveAppState(state)
    }

    
    @objc private func setScaling(_ sender: NSMenuItem) {
        guard let scale = sender.representedObject as? Double else {
            return
        }
        
        WinampTheme.scale = scale
        mainWindow.recalculateSize()
        // Clamp the window to the current screen's visible frame so Double Size
        // can't push it off the edge when it was close to one.
        if let screen = mainWindow.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            var frame = mainWindow.frame
            if frame.maxX > visible.maxX { frame.origin.x = visible.maxX - frame.width }
            if frame.minX < visible.minX { frame.origin.x = visible.minX }
            if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
            if frame.minY < visible.minY { frame.origin.y = visible.minY }
            if frame != mainWindow.frame {mainWindow.setFrameOrigin(frame.origin)}
        }
        
    }
    
    @objc private func toggleAutoPlay() {
        playlistManager.autoPlay.toggle()
        
        var state = stateManager.loadAppState()
        state.autoPlay = playlistManager.autoPlay
        stateManager.saveAppState(state)
    }

    @objc private func loadSkinAction() {
        let panel = NSOpenPanel()
        if let wsz = UTType(filenameExtension: "wsz") {
            panel.allowedContentTypes = [wsz, .zip]
        } else {
            panel.allowedContentTypes = [.zip]
        }
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false

        panel.directoryURL = lastSkinDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }

        if let lastURL = panel.urls.last {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: lastURL.path, isDirectory: &isDir)
            lastSkinDirectory = isDir.boolValue ? lastURL : lastURL.deletingLastPathComponent()
        }
        
        Task { @MainActor [weak self] in
            await self?.applySkin(from: url)
        }
    }

    /// Applies a skin file, persists the choice, and refreshes all skinned
    /// windows. Shared by the "Load Skin…" menu item and skin files opened
    /// from Finder (double-click on a `.wsz`), so both entry points behave
    /// identically.
    @MainActor
    private func applySkin(from url: URL) async {
        do {
            try await SkinManager.shared.loadSkin(from: url)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Failed to load skin"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return
        }
        var state = stateManager.loadAppState()
        state.skinPath = url.path
        stateManager.saveAppState(state)
        mainWindow.recalculateSize()
        mainWindow.applyRegionMaskFromCurrentSkin()
    }


    // MARK: - System Tray
    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
                button.image = NSImage(systemSymbolName: "chart.bar.xaxis",
                                       accessibilityDescription: "McAmp")
                button.image?.isTemplate = true
            }

        let menu = NSMenu()
        
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }
        
        menu.addItem(item("Show Player", #selector(showPlayerAction)))
        menu.addItem(.separator())
        menu.addItem(item("Play/Pause", #selector(togglePlayPause)))
        menu.addItem(item("Stop", #selector(stopAction)))
        menu.addItem(item("Next Track", #selector(nextAction)))
        menu.addItem(item("Previous Track", #selector(prevAction)))
        menu.addItem(.separator())
        menu.addItem(item("Repeat", #selector(toggleRepeat)))
        menu.addItem(item("Shuffle", #selector(toggleShuffle)))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Hide Player", action: #selector(NSApplication.hide(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))

        statusItem.menu = menu
    }

    // MARK: - Jump to File
    @objc func presentJumpToFileWindow() {
        if jumpToFileWindow == nil {
            let panel = JumpToFileWindow()
            panel.jumpDelegate = self
            jumpToFileWindow = panel
        }
        jumpToFileWindow?.present(over: mainWindow)
    }

    private func installJumpToFileShortcut() {
        // Ctrl+J — Cmd+J is handled by the menu key equivalent.
        jumpToFileMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isCtrlJ = mods == .control && event.charactersIgnoringModifiers?.lowercased() == "j"
            if isCtrlJ {
                self?.presentJumpToFileWindow()
                return nil
            }
            return event
        }
    }
}

// MARK: - Menu validation
extension AppDelegate: NSMenuItemValidation {
    /// Keeps the View-menu checkmarks in sync however the panels were toggled
    /// (menu, player buttons, corner popup) — the items are static, so their
    /// `state` must be refreshed each time the menu opens.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleEQ):
            menuItem.state = (mainWindow?.showEqualizer ?? false) ? .on : .off
        case #selector(togglePL):
            menuItem.state = (mainWindow?.showPlaylist ?? false) ? .on : .off
        case #selector(toggleAlwaysOnTop):
            menuItem.state = (mainWindow?.alwaysOnTop ?? false) ? .on : .off
        case #selector(setScaling):
            let scale = menuItem.representedObject as? CGFloat ?? 0
            menuItem.state = abs(WinampTheme.scale - scale) < 0.001 ? .on : .off
        case #selector(toggleAutoPlay):
            menuItem.state = (playlistManager?.autoPlay ?? false) ? .on : .off
        case #selector(importFromMusicLibraryAction):
            return importMusicController == nil
        case #selector(toggleShuffle):
            menuItem.state = (playlistManager?.isShuffle ?? false) ? .on : .off
        case #selector(toggleRepeat):
            menuItem.state = audioEngine.repeatMode != .off ? .on : .off
        default:
            break
        }
        return true
    }
}

// MARK: - JumpToFileDelegate
extension AppDelegate: JumpToFileDelegate {
    var jumpCandidates: [JumpFilter.Candidate] {
        playlistManager.tracks.enumerated().map { idx, track in
            JumpFilter.Candidate(
                index: idx,
                displayTitle: track.displayTitle,
                filename: track.url.lastPathComponent
            )
        }
    }

    var currentTrackIndex: Int? {
        playlistManager.currentIndex >= 0 ? playlistManager.currentIndex : nil
    }

    func playTrack(atPlaylistIndex index: Int) {
        playlistManager.playTrack(at: index)
    }
}

