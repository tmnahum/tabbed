import XCTest
import AppKit
import ApplicationServices
@testable import Tabbed

final class TabSpringLoadingTests: XCTestCase {
    private func makeWindow(id: CGWindowID, pinState: WindowPinState = .none) -> WindowInfo {
        WindowInfo(
            id: id,
            element: AXUIElementCreateApplication(1),
            ownerPID: 1,
            bundleID: "com.example.test",
            title: "Window \(id)",
            appName: "Test",
            pinState: pinState
        )
    }

    private func makePanel(group: TabGroup, config: TabBarConfig) -> TabBarPanel {
        let panel = TabBarPanel()
        panel.setFrame(NSRect(x: 0, y: 0, width: 600, height: TabBarPanel.tabBarHeight), display: false)
        panel.group = group
        panel.tabBarConfig = config
        return panel
    }

    private func makeConfig(superpinnedBeforeHandle: Bool = true) -> TabBarConfig {
        TabBarConfig(
            style: .compact,
            showDragHandle: true,
            superpinnedTabsBeforeHandle: superpinnedBeforeHandle
        )
    }

    // MARK: - Tab lookup (compact: 240pt tabs, content starts at 4 + 16)

    func testTabLookupMapsPointsToTabs() {
        let group = TabGroup(windows: [makeWindow(id: 1), makeWindow(id: 2)], frame: .zero)
        let config = makeConfig()
        let panel = makePanel(group: group, config: config)

        XCTAssertNil(panel.tabWindowID(at: NSPoint(x: 10, y: 14)), "drag handle")
        XCTAssertEqual(panel.tabWindowID(at: NSPoint(x: 30, y: 14)), 1)
        XCTAssertEqual(panel.tabWindowID(at: NSPoint(x: 250, y: 14)), 1)
        XCTAssertEqual(panel.tabWindowID(at: NSPoint(x: 270, y: 14)), 2)
        XCTAssertNil(panel.tabWindowID(at: NSPoint(x: 550, y: 14)), "empty bar")
    }

    func testTabLookupSkipsSeparators() {
        let group = TabGroup(
            windows: [makeWindow(id: 1), .separator(withID: 9), makeWindow(id: 2)],
            frame: .zero
        )
        let config = makeConfig()
        let panel = makePanel(group: group, config: config)
        // 554pt for tabs, 2pt spacing, weight 2.5: tabs 220.8, separator 110.4.
        XCTAssertEqual(panel.tabWindowID(at: NSPoint(x: 100, y: 14)), 1)
        XCTAssertNil(panel.tabWindowID(at: NSPoint(x: 300, y: 14)))
        XCTAssertEqual(panel.tabWindowID(at: NSPoint(x: 400, y: 14)), 2)
    }

    func testTabLookupFindsSuperpinnedTabsOnEitherSideOfHandle() {
        let group = TabGroup(
            windows: [makeWindow(id: 1, pinState: .super), makeWindow(id: 2)],
            frame: .zero
        )
        let before = makeConfig(superpinnedBeforeHandle: true)
        let beforePanel = makePanel(group: group, config: before)
        XCTAssertEqual(beforePanel.tabWindowID(at: NSPoint(x: 10, y: 14)), 1)
        XCTAssertNil(beforePanel.tabWindowID(at: NSPoint(x: 42, y: 14)), "drag handle")
        XCTAssertEqual(beforePanel.tabWindowID(at: NSPoint(x: 70, y: 14)), 2)

        let after = makeConfig(superpinnedBeforeHandle: false)
        let afterPanel = makePanel(group: group, config: after)
        XCTAssertNil(afterPanel.tabWindowID(at: NSPoint(x: 10, y: 14)), "drag handle")
        XCTAssertEqual(afterPanel.tabWindowID(at: NSPoint(x: 40, y: 14)), 1)
        XCTAssertEqual(afterPanel.tabWindowID(at: NSPoint(x: 70, y: 14)), 2)
    }

    // MARK: - Spring loading (tab 1 at x < 100, tab 2 at 100..<200, nothing beyond)

    private func makeSpringLoadingView() -> TabSpringLoadingView {
        let view = TabSpringLoadingView(frame: NSRect(x: 0, y: 0, width: 300, height: 28))
        view.tabAtPoint = { $0.x < 100 ? 1 : $0.x < 200 ? 2 : nil }
        return view
    }

    func testOverlayLetsMouseEventsThrough() {
        XCTAssertNil(makeSpringLoadingView().hitTest(NSPoint(x: 50, y: 14)))
    }

    func testSpringLoadingIsOnlyEnabledOverTabs() {
        let view = makeSpringLoadingView()
        let drag = FakeDraggingInfo(x: 50)
        XCTAssertEqual(view.springLoadingEntered(drag), .enabled)
        drag.draggingLocation.x = 250
        XCTAssertEqual(view.springLoadingUpdated(drag), [])
    }

    func testHoverTimerRestartsOnlyWhenCrossingToAnotherTab() {
        let view = makeSpringLoadingView()
        let drag = FakeDraggingInfo(x: 50)
        _ = view.springLoadingEntered(drag)
        drag.draggingLocation.x = 60
        _ = view.springLoadingUpdated(drag)
        XCTAssertEqual(drag.resetCount, 0)
        drag.draggingLocation.x = 150
        XCTAssertEqual(view.springLoadingUpdated(drag), .enabled)
        XCTAssertEqual(drag.resetCount, 1)
    }

    func testActivationSelectsHoveredTab() {
        let view = makeSpringLoadingView()
        var activated: [CGWindowID] = []
        view.onSpringLoadTab = { activated.append($0) }
        let drag = FakeDraggingInfo(x: 150)
        _ = view.springLoadingEntered(drag)
        view.springLoadingActivated(true, draggingInfo: drag)
        view.springLoadingActivated(false, draggingInfo: drag)
        XCTAssertEqual(activated, [2])
    }

    func testHighlightFollowsDragAndClearsOnExitAndEnd() {
        let view = makeSpringLoadingView()
        var highlighted: CGWindowID?
        view.onSpringLoadHighlight = { highlighted = $0 }
        let drag = FakeDraggingInfo(x: 50)
        _ = view.springLoadingEntered(drag)
        XCTAssertNil(highlighted, "system reports no highlight")

        drag.springLoadingHighlight = .standard
        view.springLoadingHighlightChanged(drag)
        XCTAssertEqual(highlighted, 1)
        drag.draggingLocation.x = 150
        _ = view.springLoadingUpdated(drag)
        XCTAssertEqual(highlighted, 2)
        view.springLoadingExited(drag)
        XCTAssertNil(highlighted)

        _ = view.springLoadingEntered(drag)
        XCTAssertEqual(highlighted, 2)
        view.draggingEnded(drag)
        XCTAssertNil(highlighted)
    }
}

private final class FakeDraggingInfo: NSObject, NSDraggingInfo {
    var draggingLocation: NSPoint
    var springLoadingHighlight: NSSpringLoadingHighlight = .none
    var resetCount = 0

    init(x: CGFloat) {
        draggingLocation = NSPoint(x: x, y: 14)
    }

    func resetSpringLoading() { resetCount += 1 }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { NSPasteboard(name: .drag) }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions,
        for view: NSView?,
        classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
