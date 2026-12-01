import Cocoa
import Testing
@testable import McAmp

@MainActor
@Suite("WindowDockingController menu bar clamping")
struct WindowDockingControllerTests {

    private func makeWindow(frame: NSRect, visible: Bool = true) -> NSWindow {
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        if visible {
            window.orderFront(nil)
        }
        return window
    }

    private func snap(_ id: DockWindowID, above targetFrame: NSRect, controller: WindowDockingController) {
        let startOrigin = NSPoint(x: targetFrame.minX, y: targetFrame.maxY + 10)
        controller.beginDragging(id, mouseLocation: startOrigin)
        controller.endDragging(mouseLocation: startOrigin)
    }

    @Test func dockedWindowsBelowMainStopWhenMainHitsMenuBar() throws {
        let screen = try #require(NSScreen.main)
        let visibleMaxY = screen.visibleFrame.maxY
        let startX = screen.visibleFrame.minX + 100
        let mainHeight: CGFloat = 116
        let eqHeight: CGFloat = 116
        let plHeight: CGFloat = 116

        let mainWindow = makeWindow(frame: NSRect(x: startX, y: visibleMaxY - mainHeight - 40, width: 275, height: mainHeight))
        let eqWindow = makeWindow(frame: NSRect(x: startX, y: 0, width: 275, height: eqHeight))
        let plWindow = makeWindow(frame: NSRect(x: startX, y: 0, width: 275, height: plHeight))
        defer {
            mainWindow.orderOut(nil)
            eqWindow.orderOut(nil)
            plWindow.orderOut(nil)
        }

        let controller = WindowDockingController()
        controller.register(mainWindow, as: .main)
        controller.register(eqWindow, as: .equalizer)
        controller.register(plWindow, as: .playlist)
        controller.dock(.equalizer, to: .main)
        controller.dock(.playlist, to: .equalizer)

        let dragStart = NSPoint(x: startX + 50, y: visibleMaxY - 45)
        controller.beginDragging(.main, mouseLocation: dragStart)
        // Drag 150pt up (past the 40pt headroom to menu bar) and 25pt right.
        controller.updateDragging(mouseLocation: NSPoint(x: dragStart.x + 25, y: dragStart.y + 150))
        controller.endDragging(mouseLocation: NSPoint(x: dragStart.x + 25, y: dragStart.y + 150))

        #expect(mainWindow.frame.maxY == visibleMaxY)
        #expect(mainWindow.frame.minX == startX + 25)
        #expect(eqWindow.frame.maxY == mainWindow.frame.minY)
        #expect(eqWindow.frame.minX == startX + 25)
        #expect(plWindow.frame.maxY == eqWindow.frame.minY)
        #expect(plWindow.frame.minX == startX + 25)
    }

    @Test func mainStopsWhenWindowDockedAboveHitsMenuBar() throws {
        let screen = try #require(NSScreen.main)
        let visibleMaxY = screen.visibleFrame.maxY
        let startX = screen.visibleFrame.minX + 100
        let mainHeight: CGFloat = 116
        let eqHeight: CGFloat = 116
        let plHeight: CGFloat = 116

        let mainWindow = makeWindow(frame: NSRect(x: startX, y: visibleMaxY - mainHeight - eqHeight - 40, width: 275, height: mainHeight))
        let eqWindow = makeWindow(frame: NSRect(x: startX, y: mainWindow.frame.maxY + 10, width: 275, height: eqHeight))
        let plWindow = makeWindow(frame: NSRect(x: startX, y: 0, width: 275, height: plHeight))
        defer {
            mainWindow.orderOut(nil)
            eqWindow.orderOut(nil)
            plWindow.orderOut(nil)
        }

        let controller = WindowDockingController()
        controller.register(mainWindow, as: .main)
        controller.register(eqWindow, as: .equalizer)
        controller.register(plWindow, as: .playlist)
        snap(.equalizer, above: mainWindow.frame, controller: controller)
        controller.dock(.playlist, to: .main)

        #expect(eqWindow.frame.minY == mainWindow.frame.maxY)

        let dragStart = NSPoint(x: startX + 50, y: mainWindow.frame.maxY - 5)
        controller.beginDragging(.main, mouseLocation: dragStart)
        // Drag 150pt up (eq only has 40pt headroom before menu bar).
        controller.updateDragging(mouseLocation: NSPoint(x: dragStart.x + 15, y: dragStart.y + 150))

        #expect(eqWindow.frame.maxY == visibleMaxY)
        #expect(mainWindow.frame.maxY == eqWindow.frame.minY)
        #expect(plWindow.frame.maxY == mainWindow.frame.minY)
        #expect(mainWindow.frame.minX == startX + 15)
        #expect(eqWindow.frame.minX == startX + 15)
        #expect(plWindow.frame.minX == startX + 15)

        // Dragging back down below the clamp threshold moves all windows down synchronously.
        controller.updateDragging(mouseLocation: NSPoint(x: dragStart.x + 15, y: dragStart.y + 10))
        controller.endDragging(mouseLocation: NSPoint(x: dragStart.x + 15, y: dragStart.y + 10))

        #expect(eqWindow.frame.maxY == visibleMaxY - 30)
        #expect(mainWindow.frame.maxY == eqWindow.frame.minY)
        #expect(plWindow.frame.maxY == mainWindow.frame.minY)
    }

    @Test func mainStopsWhenBothOtherWindowsAreStackedAboveMain() throws {
        let screen = try #require(NSScreen.main)
        let visibleMaxY = screen.visibleFrame.maxY
        let startX = screen.visibleFrame.minX + 100
        let panelHeight: CGFloat = 116

        let mainWindow = makeWindow(frame: NSRect(x: startX, y: visibleMaxY - panelHeight * 3 - 40, width: 275, height: panelHeight))
        let eqWindow = makeWindow(frame: NSRect(x: startX, y: mainWindow.frame.maxY + 10, width: 275, height: panelHeight))
        let plWindow = makeWindow(frame: NSRect(x: startX, y: mainWindow.frame.maxY + panelHeight + 30, width: 275, height: panelHeight))
        defer {
            mainWindow.orderOut(nil)
            eqWindow.orderOut(nil)
            plWindow.orderOut(nil)
        }

        let controller = WindowDockingController()
        controller.register(mainWindow, as: .main)
        controller.register(eqWindow, as: .equalizer)
        controller.register(plWindow, as: .playlist)
        snap(.equalizer, above: mainWindow.frame, controller: controller)
        snap(.playlist, above: eqWindow.frame, controller: controller)

        #expect(eqWindow.frame.minY == mainWindow.frame.maxY)
        #expect(plWindow.frame.minY == eqWindow.frame.maxY)

        let dragStart = NSPoint(x: startX + 50, y: mainWindow.frame.maxY - 5)
        controller.beginDragging(.main, mouseLocation: dragStart)
        controller.updateDragging(mouseLocation: NSPoint(x: dragStart.x, y: dragStart.y + 200))
        controller.endDragging(mouseLocation: NSPoint(x: dragStart.x, y: dragStart.y + 200))

        #expect(plWindow.frame.maxY == visibleMaxY)
        #expect(eqWindow.frame.maxY == plWindow.frame.minY)
        #expect(mainWindow.frame.maxY == eqWindow.frame.minY)
    }

    @Test func hiddenWindowAboveMainDoesNotBlockMainFromMenuBar() throws {
        let screen = try #require(NSScreen.main)
        let visibleMaxY = screen.visibleFrame.maxY
        let startX = screen.visibleFrame.minX + 100
        let panelHeight: CGFloat = 116

        let mainWindow = makeWindow(frame: NSRect(x: startX, y: visibleMaxY - panelHeight * 2 - 40, width: 275, height: panelHeight))
        let eqWindow = makeWindow(frame: NSRect(x: startX, y: mainWindow.frame.maxY + 10, width: 275, height: panelHeight))
        defer {
            mainWindow.orderOut(nil)
            eqWindow.orderOut(nil)
        }

        var eqHidden = false
        let controller = WindowDockingController()
        controller.isHiddenProvider = { id in id == .equalizer && eqHidden }
        controller.register(mainWindow, as: .main)
        controller.register(eqWindow, as: .equalizer)
        snap(.equalizer, above: mainWindow.frame, controller: controller)

        eqHidden = true
        controller.hide(.equalizer)
        eqWindow.orderOut(nil)

        let dragStart = NSPoint(x: startX + 50, y: mainWindow.frame.maxY - 5)
        controller.beginDragging(.main, mouseLocation: dragStart)
        controller.updateDragging(mouseLocation: NSPoint(x: dragStart.x, y: dragStart.y + 300))
        controller.endDragging(mouseLocation: NSPoint(x: dragStart.x, y: dragStart.y + 300))

        #expect(mainWindow.frame.maxY == visibleMaxY)
    }
}
