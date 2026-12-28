import AppKit

/// Transparent overlay that makes tabs spring-loaded: hovering a tab while dragging
/// anything (files, text, images…) switches to it, so the drag can continue into its window.
///
/// AppKit offers spring loading for any drag type and applies the user's system-wide delay.
/// This can't live on the tab bar's NSHostingView, which opts itself out of spring loading.
final class TabSpringLoadingView: NSView, NSSpringLoadingDestination {
    /// Resolves the tab under a point in window coordinates.
    var tabAtPoint: ((NSPoint) -> CGWindowID?)?
    var onSpringLoadTab: ((CGWindowID) -> Void)?
    var onSpringLoadHighlight: ((CGWindowID?) -> Void)?

    private var springLoadTarget: CGWindowID?
    private var highlightedTab: CGWindowID?

    /// Mouse events belong to the tab bar underneath; drags don't go through hitTest.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func springLoadingEntered(_ draggingInfo: NSDraggingInfo) -> NSSpringLoadingOptions {
        springLoadTarget = tabAtPoint?(draggingInfo.draggingLocation)
        updateHighlight(draggingInfo)
        return springLoadTarget == nil ? [] : .enabled
    }

    func springLoadingUpdated(_ draggingInfo: NSDraggingInfo) -> NSSpringLoadingOptions {
        let target = tabAtPoint?(draggingInfo.draggingLocation)
        if target != springLoadTarget {
            springLoadTarget = target
            draggingInfo.resetSpringLoading()
        }
        updateHighlight(draggingInfo)
        return target == nil ? [] : .enabled
    }

    func springLoadingActivated(_ activated: Bool, draggingInfo: NSDraggingInfo) {
        guard activated, let springLoadTarget else { return }
        onSpringLoadTab?(springLoadTarget)
    }

    func springLoadingHighlightChanged(_ draggingInfo: NSDraggingInfo) {
        updateHighlight(draggingInfo)
    }

    func springLoadingExited(_ draggingInfo: NSDraggingInfo) {
        endSpringLoading()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        endSpringLoading()
    }

    private func endSpringLoading() {
        springLoadTarget = nil
        setHighlightedTab(nil)
    }

    private func updateHighlight(_ draggingInfo: NSDraggingInfo) {
        setHighlightedTab(draggingInfo.springLoadingHighlight == .none ? nil : springLoadTarget)
    }

    private func setHighlightedTab(_ windowID: CGWindowID?) {
        guard windowID != highlightedTab else { return }
        highlightedTab = windowID
        onSpringLoadHighlight?(windowID)
    }
}
