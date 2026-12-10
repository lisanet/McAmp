import Cocoa
import Combine

class LCDDisplay: NSView {
    var text: String = "" {
        didSet {
            guard text != oldValue else { return }
            prepareScrolling()
            needsDisplay = true
        }
    }
    var duration: String = "" {
        didSet {
            guard duration != oldValue else { return }
            needsDisplay = true
        }
    }
    var isScrolling = true

    private var textSheet: NSImage?
    private var renderedTitle: NSImage?
    private var renderedCycle: NSImage?
    private var scrollOffset: CGFloat = 0
    private var scrollTimer: Timer?
    private let framesPerSecond: TimeInterval = 30
    private let scrollSpeed: CGFloat = 0.5
    private let separator = "   ***   "
    /// Fixed band on the right edge of the LCD reserved for the duration display.
    private let durationZoneWidth: CGFloat = 30
    /// Usable width for the scrolling title, i.e. the display minus the duration band.
    private var textZoneWidth: CGFloat { max(0, bounds.width - durationZoneWidth) }
    private var titleWidth: CGFloat = 0
    private var cycleText: String = ""
    private var cycleWidth: CGFloat = 0
    private var pauseTicksRemaining: Int = 0
    private let initialPauseSeconds: CGFloat = 1.5
    private var skinObserver: AnyCancellable?
    private var overlayText: String?
    private var overlayClearTimer: Timer?

    func showOverlay(_ text: String, duration: TimeInterval = 1.0) {
        overlayText = text
        needsDisplay = true
        overlayClearTimer?.invalidate()
        overlayClearTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            self?.overlayText = nil
            self?.needsDisplay = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        startScrolling()
        skinObserver = SkinManager.shared.$currentSkin
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.prepareScrolling()
                self.needsDisplay = true
            }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func textWidth(_ str: String) -> CGFloat {
        return TextSpriteRenderer.width(of: str)
    }

    private func renderSkinnedText(_ string: String, width: CGFloat, sheet: NSImage) -> NSImage {
        let imageSize = NSSize(width: ceil(width), height: TextSpriteRenderer.glyphHeight)
        let image = NSImage(size: imageSize)
        image.lockFocus()
        defer { image.unlockFocus() }

        NSGraphicsContext.current?.imageInterpolation = .none
        TextSpriteRenderer.draw(string, at: .zero, sheet: sheet)
        return image
    }
    
    private func prepareScrolling() {
        scrollOffset = 0
        pauseTicksRemaining = Int(framesPerSecond * initialPauseSeconds)
        textSheet = WinampTheme.provider.textSheet
        
        titleWidth = textWidth(text)
        cycleText = text + separator
        cycleWidth = textWidth(cycleText)

        renderedTitle = nil
        renderedCycle = nil
        
        if let sheet = textSheet, !text.isEmpty {
            renderedTitle = renderSkinnedText(text, width: titleWidth, sheet: sheet)
            renderedCycle = renderSkinnedText(cycleText, width: cycleWidth, sheet: sheet)
        }
        needsDisplay = true
    }
    
    private func startScrolling() {
        let timer = Timer(timeInterval: 1.0 / framesPerSecond, repeats: true) { [weak self] _ in
            guard let self = self, self.isScrolling, !self.text.isEmpty,
                  self.overlayText == nil, self.titleWidth > self.textZoneWidth
            else { return }

            if self.pauseTicksRemaining > 0 {
                self.pauseTicksRemaining -= 1
                return
            }

            self.scrollOffset += self.scrollSpeed
            if self.scrollOffset >= cycleWidth {
                self.scrollOffset -= cycleWidth
            }
            self.needsDisplay = true
        }
        RunLoop.main.add(timer, forMode: .common)
        scrollTimer = timer
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawSkinned()
    }

    private func drawSkinned() {
        guard textSheet != nil else { return }
        let y = (bounds.height - TextSpriteRenderer.glyphHeight) / 2
        if let overlay = overlayText, let sheet = textSheet {
            TextSpriteRenderer.draw(overlay, at: NSPoint(x: 2, y: y), sheet: sheet)
            return
        }

        guard !text.isEmpty else { return }
        NSGraphicsContext.current?.imageInterpolation = .none

        if titleWidth <= textZoneWidth || !isScrolling {
            renderedTitle?.draw(at: NSPoint(x: 2, y: y), from: .zero, operation: .sourceOver, fraction: 1.0)
        } else {
            // Clip to the title zone so scrolling glyphs never slip under the
            // duration digits drawn in the reserved band on the right.
            let cg = NSGraphicsContext.current?.cgContext
            cg?.saveGState()
            cg?.addRect(CGRect(x: 0, y: 0, width: textZoneWidth, height: bounds.height))
            cg?.clip()
            var startX = 2.0 - scrollOffset
            while startX < textZoneWidth {
                renderedCycle?.draw(at: NSPoint(x: startX, y: y), from: .zero, operation: .sourceOver, fraction: 1.0)
                startX += cycleWidth
            }
            cg?.restoreGState()
        }

        drawDuration(at: y)
    }

    /// Draws the duration right-aligned inside the reserved band on the right
    /// edge. Overlong values are cut off at the view border rather than
    /// spilling into the scrolling-title zone.
    private func drawDuration(at y: CGFloat) {
        guard !duration.isEmpty, let sheet = textSheet else { return }
        var x = bounds.width - textWidth(duration)
        x = max(x, textZoneWidth)
        TextSpriteRenderer.draw(duration, at: NSPoint(x: x, y: y), sheet: sheet)
    }

    deinit {
        scrollTimer?.invalidate()
        overlayClearTimer?.invalidate()
    }
}
