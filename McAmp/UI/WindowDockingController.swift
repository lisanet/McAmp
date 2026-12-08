import Cocoa

// One independent NSWindow per Winamp panel. Parent links form a tree rooted at MAIN.
enum DockWindowID: CaseIterable, Hashable {
    case main, equalizer, playlist
}

enum DockSide { case below, above, left, right }

private final class DockPreviewView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
        bounds.fill()
        NSColor.controlAccentColor.setStroke()
        let outline = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        outline.lineWidth = 3
        outline.stroke()
    }
}

private final class DockPreviewWindow: NSWindow {
    init(frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        ignoresMouseEvents = true
        hasShadow = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = DockPreviewView(frame: NSRect(origin: .zero, size: frame.size))
    }
}

final class WindowDockingController {
    private struct SnapCandidate {
        let member: DockWindowID
        let target: DockWindowID
        let delta: NSPoint
        let distance: CGFloat
    }

    private let snapDistance: CGFloat = 50
    /// The mouse must travel this far before the blue preview frame shows up,
    /// so that a plain click on the title bar does not flash the outline.
    private let dragPreviewThreshold: CGFloat = 3
    private var windows: [DockWindowID: NSWindow] = [:]
    private var parent: [DockWindowID: DockWindowID] = [:]
    private var draggedID: DockWindowID?
    private var dragStartMouse: NSPoint = .zero
    private var dragStartFrames: [DockWindowID: NSRect] = [:]
    private var draggedGroup = Set<DockWindowID>()
    private var previews: [DockWindowID: DockPreviewWindow] = [:]
    private var currentSnap: SnapCandidate?
    /// True once the pointer has travelled far enough to count as a real drag.
    /// Latches on so the blue outline stays visible for the rest of the gesture.
    private var dragInProgress = false
    private var mainMoveObserver: NSObjectProtocol?
    private var lastMainOrigin: NSPoint = .zero
    private var movingGroupInternally = false
    var isHiddenProvider: (DockWindowID) -> Bool = { _ in false }
    
    deinit {
        if let mainMoveObserver { NotificationCenter.default.removeObserver(mainMoveObserver) }
    }

    func register(_ window: NSWindow, as id: DockWindowID) {
        windows[id] = window
        if id == .main {
            lastMainOrigin = window.frame.origin
            mainMoveObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification, object: window, queue: .main
            ) { [weak self] _ in self?.mainWindowMoved() }
        }
    }

    // A scale change is not a playlist resize: keep the docking topology and
    // rebuild child origins from their former attachment edges.
    func windowFrames() -> [DockWindowID: NSRect] {
        Dictionary(uniqueKeysWithValues: windows.map { ($0.key, $0.value.frame) })
    }

    func repositionAfterScale(from old: [DockWindowID: NSRect], ratio: CGFloat) {
        guard ratio > 0 else { return }
        movingGroupInternally = true
        defer {
            lastMainOrigin = windows[.main]?.frame.origin ?? lastMainOrigin
            movingGroupInternally = false
        }

        var positioned: Set<DockWindowID> = [.main]
        // Parent-first order, including MAIN -> PLAYLIST -> EQ.
        for _ in 0..<2 {
            for child in [DockWindowID.equalizer, .playlist] where !positioned.contains(child) {
                guard let p = parent[child], positioned.contains(p),
                      let oldParent = old[p], let oldChild = old[child],
                      let newParent = windows[p]?.frame,
                      let childWindow = windows[child] else { continue }
                let newChild = childWindow.frame
                let tolerance: CGFloat = 2
                let left = abs(oldChild.maxX - oldParent.minX) <= tolerance
                let right = abs(oldChild.minX - oldParent.maxX) <= tolerance
                let below = abs(oldChild.maxY - oldParent.minY) <= tolerance
                let above = abs(oldChild.minY - oldParent.maxY) <= tolerance

                // Scale relative offsets when panels are not precisely touching;
                // snap exact former edges to exact new edges to avoid rounding gaps.
                var x = newParent.minX + (oldChild.minX - oldParent.minX) * ratio
                var top = newParent.maxY + (oldChild.maxY - oldParent.maxY) * ratio
                if left { x = newParent.minX - newChild.width }
                if right { x = newParent.maxX }
                if below { top = newParent.minY }
                if above { top = newParent.maxY + newChild.height }
                childWindow.setFrameOrigin(NSPoint(x: x, y: top - newChild.height))
                positioned.insert(child)
            }
        }
    }

    // Persist absolute screen positions and logical parent relationships.
    func captureLayout() -> DockLayoutState {
        func point(_ id: DockWindowID) -> DockPoint? {
            guard let origin = windows[id]?.frame.origin else { return nil }
            return DockPoint(x: Double(origin.x), y: Double(origin.y))
        }
        func name(_ id: DockWindowID?) -> String? {
            switch id {
            case .main: return "main"
            case .equalizer: return "equalizer"
            case .playlist: return "playlist"
            case nil: return nil
            }
        }
        return DockLayoutState(
            main: point(.main),
            equalizer: point(.equalizer),
            playlist: point(.playlist),
            equalizerParent: name(parent[.equalizer]),
            playlistParent: name(parent[.playlist])
        )
    }

    @discardableResult
    func restoreLayout(_ state: DockLayoutState) -> Bool {
        guard let main = state.main, let eq = state.equalizer,
              let pl = state.playlist else { return false }

        func identifier(_ name: String?) -> DockWindowID? {
            switch name {
            case "main": return .main
            case "equalizer": return .equalizer
            case "playlist": return .playlist
            default: return nil
            }
        }
        guard let eqParent = identifier(state.equalizerParent),
              let playlistParent = identifier(state.playlistParent),
              (eqParent == .main || eqParent == .playlist),
              (playlistParent == .main || playlistParent == .equalizer),
              !(eqParent == .playlist && playlistParent == .equalizer) else {
            return false
        }
        guard let mainWindow = windows[.main],
              let eqWindow = windows[.equalizer],
              let plWindow = windows[.playlist] else { return false }

        let positions: [(NSWindow, DockPoint)] = [(mainWindow, main), (eqWindow, eq), (plWindow, pl)]
        
        // Reject stale layouts when monitors were disconnected or rearranged.
        guard positions.allSatisfy({ window, point in
            let proposed = NSRect(origin: NSPoint(x: point.x, y: point.y), size: window.frame.size)
            return NSScreen.screens.contains {
                $0.visibleFrame.intersection(proposed).width >= proposed.width * 0.5 &&
                $0.visibleFrame.intersection(proposed).height >= proposed.height * 0.5
            }
        }) else { return false }

        movingGroupInternally = true
        for (window, point) in positions {
            window.setFrameOrigin(NSPoint(x: point.x, y: point.y))
        }
        lastMainOrigin = mainWindow.frame.origin
        movingGroupInternally = false
        parent[.equalizer] = eqParent
        parent[.playlist] = playlistParent
        return true
    }

    // Initial docking, or explicit layout reset. Descendants follow their parent.
    func dock(_ child: DockWindowID, to target: DockWindowID) {
        guard child != .main, child != target,
              !descendants(of: child).contains(target),
              let childWindow = windows[child], let targetWindow = windows[target] else { return }
        let previous = childWindow.frame.origin
        let newOrigin = NSPoint(x: targetWindow.frame.minX, y: targetWindow.frame.minY - childWindow.frame.height)
        parent[child] = target
        childWindow.setFrameOrigin(newOrigin)
        moveDockedChildren(of: child, by: NSPoint(x: newOrigin.x - previous.x, y: newOrigin.y - previous.y))
    }

    func beginDragging(_ id: DockWindowID, mouseLocation: NSPoint) {
        guard draggedID == nil, windows[id] != nil else { return }
        draggedID = id
        dragInProgress = false
        dragStartMouse = mouseLocation
        draggedGroup = descendants(of: id).union([id])
        dragStartFrames = Dictionary(uniqueKeysWithValues: draggedGroup.compactMap { member in
            windows[member].map { (member, $0.frame) }
        })
        currentSnap = nil

        // Main player drags the REAL windows, live. No outline.
        if id == .main { return }

        // Panels stay inert until the pointer actually leaves the click site
        // (see dragPreviewThreshold), so a stray tap never flashes the
        // outline. The outlines are created lazily in updateDragging.
    }

    func updateDragging(mouseLocation: NSPoint) {
        guard let id = draggedID else { return }
        let rawDelta = NSPoint(x: mouseLocation.x - dragStartMouse.x, y: mouseLocation.y - dragStartMouse.y)

        if id == .main {
            // Main moves normally; all docked windows follow visibly.
            applyDelta(rawDelta)
            return
        }

        // A click alone must not summon the outline: require a little travel
        // first. Once the threshold is passed the drag stays armed until release.
        if hypot(rawDelta.x, rawDelta.y) >= dragPreviewThreshold {
            dragInProgress = true
        }
        guard dragInProgress else { return }

        showDragPreviews()

        currentSnap = bestSnap(rawDelta: rawDelta)
        let delta = currentSnap?.delta ?? rawDelta
        for member in draggedGroup {
            guard let start = dragStartFrames[member] else { continue }
            previews[member]?.setFrameOrigin(NSPoint(x: start.minX + delta.x, y: start.minY + delta.y))
        }
    }

    /// Creates the blue outline for the dragged group. A dragged EQ+playlist
    /// group needs an outline for BOTH windows.
    private func showDragPreviews() {
        for member in draggedGroup where previews[member] == nil {
            guard windows[member]?.isVisible == true, let frame = dragStartFrames[member] else { continue }
            let preview = DockPreviewWindow(frame: frame)
            preview.level = windows[member]?.level ?? .normal
            preview.orderFront(nil)
            previews[member] = preview
        }
    }

    func endDragging(mouseLocation: NSPoint) {
        guard let id = draggedID else { return }
        updateDragging(mouseLocation: mouseLocation)
        if id == .main {
            cleanupDrag()
            return
        }

        if let snap = currentSnap {
            // Only commit a new parent after a valid snap. No free floating panels.
            parent[snap.member] = snap.target
            applyDelta(snap.delta)
        }
        // No candidate: original frames and parent links remain untouched.
        cleanupDrag()
    }

    func moveDockedChildren(of id: DockWindowID, by delta: NSPoint) {
        for member in descendants(of: id) {
            guard let window = windows[member] else { continue }
            window.setFrameOrigin(NSPoint(x: window.frame.minX + delta.x, y: window.frame.minY + delta.y))
        }
    }

    /// Kinder von `id` erben Elternfenster und Seite von `id` und rücken nach.
    /// Hat `id` ein Kind, ist sein Elternfenster wegen der Topologie immer MAIN.
    /// Idempotent: nach dem ersten Aufruf hat `id` keine Kinder mehr.
    func hide(_ id: DockWindowID) {
        guard id != .main, let p = parent[id],
              let hidingFrame = windows[id]?.frame, let parentFrame = windows[p]?.frame else { return }
        let s = side(of: hidingFrame, relativeTo: parentFrame) ?? .below
        for child in parent.filter({ $0.value == id }).map(\.key) {
            guard let cw = windows[child] else { continue }
            parent[child] = p
            move(child, toOrigin: attachedOrigin(size: cw.frame.size, to: parentFrame, side: s))
        }
    }

    /// Liegt ein sichtbares Geschwisterfenster auf dem Platz von `id`, wird es
    /// unter `id` gehängt und auf dessen Seite dahinter zurückgeschoben.
    /// Sonst passiert nichts: `id` erscheint an seinem (mitgewanderten) Frame.
    func show(_ id: DockWindowID) {
        guard id != .main, let p = parent[id], let hiddenFrame = windows[id]?.frame,
              let parentFrame = windows[p]?.frame else { return }
        let s = side(of: hiddenFrame, relativeTo: parentFrame) ?? .below
        let slot = hiddenFrame.insetBy(dx: 1, dy: 1)
        guard let other = DockWindowID.allCases.first(where: {
                  $0 != id && !isHiddenProvider($0) && parent[$0] == p
                  && (windows[$0]?.frame.intersects(slot) ?? false)
              }), let otherFrame = windows[other]?.frame else { return }
        parent[other] = id                       // bei 3 Fenstern immer eine gültige Topologie
        move(other, toOrigin: attachedOrigin(size: otherFrame.size, to: hiddenFrame, side: s))
    }
    
    private func side(of child: NSRect, relativeTo parent: NSRect) -> DockSide? {
        let tol: CGFloat = 2
        let hOverlap = child.maxX > parent.minX && child.minX < parent.maxX
        let vOverlap = child.maxY > parent.minY && child.minY < parent.maxY
        if abs(child.maxY - parent.minY) <= tol && hOverlap { return .below }
        if abs(child.minY - parent.maxY) <= tol && hOverlap { return .above }
        if abs(child.minX - parent.maxX) <= tol && vOverlap { return .right }
        if abs(child.maxX - parent.minX) <= tol && vOverlap { return .left }
        return nil
    }
    
    private func attachedOrigin(size: NSSize, to parent: NSRect, side: DockSide) -> NSPoint {
        switch side {
        case .below: return NSPoint(x: parent.minX, y: parent.minY - size.height)
        case .above: return NSPoint(x: parent.minX, y: parent.maxY)
        case .right: return NSPoint(x: parent.maxX, y: parent.maxY - size.height)
        case .left:  return NSPoint(x: parent.minX - size.width, y: parent.maxY - size.height)
        }
    }
    
    private func move(_ id: DockWindowID, toOrigin o: NSPoint) {
        guard let w = windows[id] else { return }
        let delta = NSPoint(x: o.x - w.frame.minX, y: o.y - w.frame.minY)
        w.setFrameOrigin(o)
        moveDockedChildren(of: id, by: delta)
    }
    
    private func applyDelta(_ delta: NSPoint) {
        movingGroupInternally = true
        defer {
            movingGroupInternally = false
            if let main = windows[.main] { lastMainOrigin = main.frame.origin }
        }

        let pairs = draggedGroup.compactMap { member -> (NSWindow, NSRect)? in
            guard let start = dragStartFrames[member], let window = windows[member] else { return nil }
            return (window, start)
        }
        applyClampedDelta(delta, to: pairs)
    }

    private func applyClampedDelta(_ delta: NSPoint, to pairs: [(NSWindow, NSRect)]) {
        var minDeltaY: CGFloat = delta.y
        var applied: CGFloat = delta.y
        
        for (window, start) in pairs {
            if let maxY = window.screen?.visibleFrame.maxY {
                if window.frame.maxY + delta.y > maxY {
                    applied = maxY - window.frame.height - start.minY
                }
                if applied < minDeltaY { minDeltaY = applied }
            }
        }
        for (window, start) in pairs {
            window.setFrameOrigin(NSPoint(x: start.minX + delta.x, y: start.minY + minDeltaY))
        }
    }

    // Also handle AppDelegate / macOS moving the main window after initialization.
    private func mainWindowMoved() {
        guard !movingGroupInternally, let main = windows[.main] else { return }
        let now = main.frame.origin
        let delta = NSPoint(x: now.x - lastMainOrigin.x, y: now.y - lastMainOrigin.y)
        lastMainOrigin = now
        if delta.x != 0 || delta.y != 0 { moveDockedChildren(of: .main, by: delta) }
    }

    private func bestSnap(rawDelta: NSPoint) -> SnapCandidate? {
        var candidates: [SnapCandidate] = []
        // Any panel in the dragged group may touch an external window.
        for member in draggedGroup where member == draggedID {
            guard let start = dragStartFrames[member] else { continue }
            let moving = start.offsetBy(dx: rawDelta.x, dy: rawDelta.y)
            for targetID in DockWindowID.allCases where !draggedGroup.contains(targetID) {
                guard let targetWindow = windows[targetID], targetWindow.isVisible else { continue }
                let target = targetWindow.frame
                let origins = [
                    // Below and above: left edges coincide.
                    NSPoint(x: target.minX, y: target.minY - moving.height),
                    NSPoint(x: target.minX, y: target.maxY),
                    // Right and left: TOP edges coincide.
                    NSPoint(x: target.maxX, y: target.maxY - moving.height),
                    NSPoint(x: target.minX - moving.width, y: target.maxY - moving.height)
                ]
                for origin in origins {
                    let distance = hypot(moving.minX - origin.x, moving.minY - origin.y)
                    guard distance <= snapDistance else { continue }
                    let delta = NSPoint(x: rawDelta.x + origin.x - moving.minX, y: rawDelta.y + origin.y - moving.minY)
                    candidates.append(SnapCandidate(member: member, target: targetID, delta: delta, distance: distance))
                }
            }
        }
        return candidates.min { $0.distance < $1.distance }
    }

    private func descendants(of id: DockWindowID) -> Set<DockWindowID> {
        var result = Set<DockWindowID>()
        var changed = true
        while changed {
            changed = false
            for (child, p) in parent where (p == id || result.contains(p)) && !result.contains(child) {
                result.insert(child)
                changed = true
            }
        }
        return result
    }

    private func cleanupDrag() {
        for preview in previews.values { preview.orderOut(nil) }
        previews.removeAll()
        draggedID = nil
        draggedGroup.removeAll()
        dragStartFrames.removeAll()
        dragInProgress = false
        currentSnap = nil
    }
    
    /// Resizes a window keeping its top-left corner fixed. Windows docked to its
    /// BOTTOM edge (plus their whole subtree) follow so no gap/overlap appears.
    func resizeKeepingTopLeft(_ id: DockWindowID, to size: NSSize) {
        guard let window = windows[id] else { return }
        let old = window.frame
        let new = NSRect(x: old.minX, y: old.maxY - size.height, width: size.width, height: size.height)
        let dy = new.minY - old.minY          // >0 when shrinking, <0 when growing
        let tolerance: CGFloat = 2

        movingGroupInternally = true
        defer {
            if let main = windows[.main] { lastMainOrigin = main.frame.origin }
            movingGroupInternally = false
        }

        if dy != 0 {
            for (child, p) in parent where p == id {
                guard let childWindow = windows[child] else { continue }
                let f = childWindow.frame
                let touchesBottom = abs(f.maxY - old.minY) <= tolerance
                    && f.maxX > old.minX && f.minX < old.maxX
                guard touchesBottom else { continue }   // side-docked: top edge stays, no move
                for member in descendants(of: child).union([child]) {
                    guard let w = windows[member] else { continue }
                    w.setFrameOrigin(NSPoint(x: w.frame.minX, y: w.frame.minY + dy))
                }
            }
        }
        window.setFrame(new, display: false)
    }
    
}
