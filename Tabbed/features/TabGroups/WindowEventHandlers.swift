import AppKit

// MARK: - Screen Compensation Helpers

extension AppDelegate {

    /// Apply screen compensation: push window down for tab bar and shrink height.
    ///
    /// When `existingSqueezeDelta > 0`, the window was already squeezed but the
    /// app reverted the position. In that case we only re-push position without
    /// re-shrinking (prevents cumulative height loss on each clamp cycle).
    func applyClamp(
        element: AXUIElement,
        windowID: CGWindowID,
        frame: CGRect,
        visibleFrame: CGRect,
        existingSqueezeDelta: CGFloat = 0
    ) -> (frame: CGRect, squeezeDelta: CGFloat) {
        let result = ScreenCompensation.clampResult(frame: frame, visibleFrame: visibleFrame)
        guard result.squeezeDelta > 0 else {
            return (result.frame, result.squeezeDelta)
        }

        if existingSqueezeDelta > 0 {
            // Already squeezed — re-push position only, don't re-shrink height.
            let targetY = visibleFrame.origin.y + ScreenCompensation.tabBarHeight
            let targetFrame = CGRect(x: frame.origin.x, y: targetY,
                                     width: frame.width, height: frame.height)
            Logger.log("[CLAMP] re-push wid=\(windowID) frame=\(frame) → y=\(targetY) (height unchanged)")
            setExpectedFrame(targetFrame, for: [windowID])
            AccessibilityHelper.setPositionAsync(of: element, to: targetFrame.origin)
            return (targetFrame, existingSqueezeDelta)
        }

        // First-time squeeze: push position down and shrink height.
        Logger.log("[CLAMP] squeeze wid=\(windowID) frame=\(frame) → \(result.frame) delta=\(result.squeezeDelta)")
        setExpectedFrame(result.frame, for: [windowID])
        AccessibilityHelper.setFrameAsync(of: element, to: result.frame)

        // Quick re-check: some apps accept the position synchronously but
        // revert it asynchronously (~50-200ms). Catch it fast so the user
        // doesn't see the window jump back and forth.
        let target = result.frame
        let delta = result.squeezeDelta
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self,
                  let actual = AccessibilityHelper.getFrame(of: element),
                  abs(actual.origin.y - target.origin.y) > Self.frameTolerance else { return }
            Logger.log("[CLAMP] quick re-push wid=\(windowID) actual=\(actual) → y=\(target.origin.y)")
            self.expectedFrames.removeValue(forKey: windowID)
            self.setExpectedFrame(target, for: [windowID])
            AccessibilityHelper.setPositionAsync(of: element, to: target.origin)
        }

        return (result.frame, delta)
    }
}

// MARK: - Window Event Handlers

extension AppDelegate {
    private func scheduleFullscreenBarRepushCheck(windowID: CGWindowID, groupID: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self,
                  !self.fullscreenModeKeepsResizedWindows,
                  let group = self.groupManager.groups.first(where: { $0.id == groupID }),
                  group.displayMode == .fullscreen,
                  let window = group.windows.first(where: { $0.id == windowID }),
                  let screen = self.screenForActiveWindow(in: group) ?? self.screenForWindow(window),
                  let actualFrame = AccessibilityHelper.getFrame(of: window.element) else { return }

            let visibleFrame = CoordinateConverter.visibleFrameInAX(for: screen)
            let pushedFrame = ScreenCompensation.pushBelowTopBarWithoutStretch(
                frame: actualFrame,
                visibleFrame: visibleFrame
            )
            guard pushedFrame != actualFrame else { return }

            Logger.log("[FULLSCREEN] quick re-push wid=\(windowID) actual=\(actualFrame) -> \(pushedFrame)")
            self.expectedFrames.removeValue(forKey: windowID)
            self.setExpectedFrame(pushedFrame, for: [windowID])
            AccessibilityHelper.setFrameAsync(of: window.element, to: pushedFrame)
        }
    }

    func pushWindowBelowFullscreenBarIfNeeded(
        _ window: WindowInfo,
        in group: TabGroup,
        using frame: CGRect? = nil
    ) {
        guard group.displayMode == .fullscreen,
              !fullscreenModeKeepsResizedWindows,
              let screen = screenForActiveWindow(in: group) ?? screenForWindow(window) else { return }
        let currentFrame = frame ?? AccessibilityHelper.getFrame(of: window.element)
        guard let currentFrame else { return }
        let visibleFrame = CoordinateConverter.visibleFrameInAX(for: screen)
        let pushedFrame = ScreenCompensation.pushBelowTopBarWithoutStretch(
            frame: currentFrame,
            visibleFrame: visibleFrame
        )
        guard pushedFrame != currentFrame else { return }
        setExpectedFrame(pushedFrame, for: [window.id])
        AccessibilityHelper.setFrameAsync(of: window.element, to: pushedFrame)
        scheduleFullscreenBarRepushCheck(windowID: window.id, groupID: group.id)
    }

    func nextFocusDiagnosticSequence() -> UInt64 {
        focusDiagnosticSequence &+= 1
        return focusDiagnosticSequence
    }

    func invalidateDeferredFocusPanelOrdering(reason: String = "unspecified") {
        let previous = focusDrivenPanelOrderGeneration
        focusDrivenPanelOrderGeneration &+= 1
        Logger.log("[FOCUSDBG] invalidate-generation reason=\(reason) \(previous)->\(focusDrivenPanelOrderGeneration)")
    }

    func shouldProcessFocusDrivenPanelOrdering(for windowID: CGWindowID, source: String = "unknown") -> Bool {
        guard isCommitEchoSuppressionActive,
              let targetWindowID = pendingCommitEchoTargetWindowID else { return true }
        let shouldProcess = windowID == targetWindowID
        if !shouldProcess {
            Logger.log("[FOCUSDBG] gate drop source=\(source) window=\(windowID) target=\(targetWindowID) echoSource=\(pendingCommitEchoSource ?? "unknown")")
        } else {
            Logger.log("[FOCUSDBG] gate allow source=\(source) window=\(windowID) target=\(targetWindowID)")
        }
        return shouldProcess
    }

    func orderPanelAboveFromFocusEvent(_ panel: TabBarPanel, windowID: CGWindowID, source: String = "unknown") {
        guard shouldProcessFocusDrivenPanelOrdering(for: windowID, source: source) else { return }

        focusDrivenPanelOrderGeneration &+= 1
        let generation = focusDrivenPanelOrderGeneration
        Logger.log("[FOCUSDBG] order immediate source=\(source) window=\(windowID) generation=\(generation)")
        panel.orderAbove(windowID: windowID)
        onFocusPanelOrdered?(windowID)

        // Re-order after a delay — when the OS raises a window (dock click, Cmd-Tab,
        // third-party switcher), its reordering may finish after our orderAbove call.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak panel] in
            guard let self, let panel else { return }
            guard self.focusDrivenPanelOrderGeneration == generation else {
                Logger.log("[FOCUSDBG] order deferred drop reason=stale source=\(source) window=\(windowID) scheduledGeneration=\(generation) currentGeneration=\(self.focusDrivenPanelOrderGeneration)")
                return
            }
            guard self.shouldProcessFocusDrivenPanelOrdering(for: windowID, source: "\(source)-deferred") else {
                Logger.log("[FOCUSDBG] order deferred drop reason=gated source=\(source) window=\(windowID) generation=\(generation)")
                return
            }
            // The activation event can name the previous window while macOS
            // is still switching. Only reconcile the panel that received it.
            if let group = self.groupManager.groups.first(where: { self.tabBarPanels[$0.id] === panel }),
               let focused = self.settledFocusCorrection(
                   in: group, eventWindowID: windowID,
                   focusedWindowID: AccessibilityHelper.frontmostFocusedWindowID()
               ) {
                self.applyWindowFocus(pid: focused.ownerPID, windowID: focused.id, settled: true)
                return
            }
            Logger.log("[FOCUSDBG] order deferred apply source=\(source) window=\(windowID) generation=\(generation)")
            panel.orderAbove(windowID: windowID)
            self.onFocusPanelOrdered?(windowID)
        }
    }

    func handleWindowMoved(_ windowID: CGWindowID) {
        let containingGroups = groupManager.groups(for: windowID)
        guard !containingGroups.isEmpty,
              let windowInfo = containingGroups.compactMap({ g in g.windows.first(where: { $0.id == windowID }) }).first,
              let frame = AccessibilityHelper.getFrame(of: windowInfo.element) else { return }

        let group: TabGroup? = containingGroups.count > 1
            ? ownerGroupForWindowMove(for: windowID, currentFrame: frame, source: "windowMoved")
            : containingGroups[0]
        guard let group = group,
              let panel = tabBarPanels[group.id] else { return }

        if barDraggingGroupID == group.id || barDraggingGroupIDs.contains(group.id) { return }
        if shouldSuppress(windowID: windowID, currentFrame: frame) { return }

        if group.displayMode == .fullscreen {
            if let activeWindow = group.activeWindow,
               activeWindow.id == windowID,
               let screen = screenForWindow(activeWindow) {
                group.fullscreenState?.screenIdentity = screenIdentity(for: screen)
                syncFullscreenGroupWindows(group, preferredScreen: screen)
                refreshPanelPlacement(for: group, panel: panel, relativeTo: windowID, orderFront: false)
                evaluateAutoCapture()
            }
            pushWindowBelowFullscreenBarIfNeeded(windowInfo, in: group, using: frame)
            if containingGroups.count > 1 {
                promoteWindowOwnership(windowID: windowID, group: group)
            }
            return
        }

        let existingSqueeze = ScreenCompensation.existingSqueezeForReclamp(
            previousFrame: group.frame,
            incomingFrame: frame,
            existingSqueezeDelta: group.tabBarSqueezeDelta,
            tolerance: Self.frameTolerance
        )
        let visibleFrame = CoordinateConverter.visibleFrameInAX(at: frame.origin)
        let (adjustedFrame, squeezeDelta) = applyClamp(
            element: windowInfo.element, windowID: windowID,
            frame: frame, visibleFrame: visibleFrame,
            existingSqueezeDelta: existingSqueeze
        )

        group.frame = adjustedFrame
        group.tabBarSqueezeDelta = squeezeDelta

        let others = group.visibleWindows.filter { $0.id != windowID }
        setExpectedFrame(adjustedFrame, for: others.map(\.id))
        for window in others {
            AccessibilityHelper.setFrameAsync(of: window.element, to: adjustedFrame)
        }

        panel.positionBound(above: adjustedFrame, isVisuallyMaximized: isGroupMaximized(group).0)
        panel.orderAbove(windowID: windowID)
        if containingGroups.count > 1 {
            promoteWindowOwnership(windowID: windowID, group: group)
        }
        evaluateAutoCapture()
    }

    private func setWindowFullscreenState(_ isFullscreened: Bool, for windowID: CGWindowID) {
        for group in groupManager.groups(for: windowID) {
            if let index = group.windows.firstIndex(where: { $0.id == windowID }) {
                group.windows[index].isFullscreened = isFullscreened
            }
        }
    }

    private func setWindowElement(_ element: AXUIElement, for windowID: CGWindowID) {
        for group in groupManager.groups(for: windowID) {
            if let index = group.windows.firstIndex(where: { $0.id == windowID }) {
                group.windows[index].element = element
            }
        }
    }

    func handleWindowResized(_ windowID: CGWindowID) {
        let containingGroups = groupManager.groups(for: windowID)
        guard !containingGroups.isEmpty,
              let windowInfo = containingGroups.compactMap({ g in g.windows.first(where: { $0.id == windowID }) }).first else { return }

        // Check if a fullscreened window is exiting fullscreen.
        // This runs before the main guard because the fullscreened window
        // won't be the activeWindow (a visible tab is active instead).
        if let group = ownerGroup(for: windowID, source: "windowResized-fullscreen-check"),
           let idx = group.windows.firstIndex(where: { $0.id == windowID }),
           idx < group.windows.count,
           group.windows[idx].isFullscreened {
            let window = group.windows[idx]
            if !AccessibilityHelper.isFullScreen(window.element) {
                handleFullscreenExit(windowID: windowID, group: group)
            }
            return
        }

        guard let frame = AccessibilityHelper.getFrame(of: windowInfo.element) else { return }
        let group: TabGroup? = containingGroups.count > 1
            ? ownerGroupForWindowMove(for: windowID, currentFrame: frame, source: "windowResized")
            : containingGroups[0]
        guard let group = group,
              let panel = tabBarPanels[group.id] else { return }

        if barDraggingGroupID == group.id || barDraggingGroupIDs.contains(group.id) { return }
        if shouldSuppress(windowID: windowID, currentFrame: frame) { return }

        if AccessibilityHelper.isFullScreen(windowInfo.element) {
            Logger.log("[FULLSCREEN] Window \(windowID) entered fullscreen in group \(group.id)")
            expectedFrames.removeValue(forKey: windowID)
            setWindowFullscreenState(true, for: windowID)
            // Switch to next visible tab if available
            if let nextVisible = group.visibleWindows.first {
                group.switchTo(windowID: nextVisible.id)
                bringTabToFront(nextVisible, in: group)
            } else {
                // All windows fullscreened — hide the tab bar
                panel.orderOut(nil)
            }
            evaluateAutoCapture()
            return
        }

        if group.displayMode == .fullscreen {
            if let activeWindow = group.activeWindow,
               activeWindow.id == windowID,
               let screen = screenForWindow(activeWindow) {
                group.fullscreenState?.screenIdentity = screenIdentity(for: screen)
                syncFullscreenGroupWindows(group, preferredScreen: screen)
                refreshPanelPlacement(for: group, panel: panel, relativeTo: windowID, orderFront: false)
            }
            pushWindowBelowFullscreenBarIfNeeded(windowInfo, in: group, using: frame)
            if containingGroups.count > 1 {
                promoteWindowOwnership(windowID: windowID, group: group)
            }
            evaluateAutoCapture()
            resyncWorkItems[group.id]?.cancel()
            resyncWorkItems.removeValue(forKey: group.id)
            return
        }

        let existingSqueeze = ScreenCompensation.existingSqueezeForReclamp(
            previousFrame: group.frame,
            incomingFrame: frame,
            existingSqueezeDelta: group.tabBarSqueezeDelta,
            tolerance: Self.frameTolerance
        )

        let visibleFrame = CoordinateConverter.visibleFrameInAX(at: frame.origin)
        let (adjustedFrame, squeezeDelta) = applyClamp(
            element: windowInfo.element, windowID: windowID,
            frame: frame, visibleFrame: visibleFrame,
            existingSqueezeDelta: existingSqueeze
        )

        group.frame = adjustedFrame
        group.tabBarSqueezeDelta = squeezeDelta

        let others = group.visibleWindows.filter { $0.id != windowID }
        setExpectedFrame(adjustedFrame, for: others.map(\.id))
        for window in others {
            AccessibilityHelper.setFrameAsync(of: window.element, to: adjustedFrame)
        }

        panel.positionBound(above: adjustedFrame, isVisuallyMaximized: isGroupMaximized(group).0)
        panel.orderAbove(windowID: windowID)
        if containingGroups.count > 1 {
            promoteWindowOwnership(windowID: windowID, group: group)
        }
        evaluateAutoCapture()

        let groupID = group.id
        resyncWorkItems[groupID]?.cancel()
        let resync = DispatchWorkItem { [weak self] in
            self?.resyncWorkItems.removeValue(forKey: groupID)
            guard let self,
                  let group = self.groupManager.groups.first(where: { $0.id == groupID }),
                  let panel = self.tabBarPanels[groupID],
                  let activeWindow = group.activeWindow,
                  let currentFrame = AccessibilityHelper.getFrame(of: activeWindow.element) else { return }

            let existingSqueeze = ScreenCompensation.existingSqueezeForReclamp(
                previousFrame: group.frame,
                incomingFrame: currentFrame,
                existingSqueezeDelta: group.tabBarSqueezeDelta,
                tolerance: Self.frameTolerance
            )
            let visibleFrame = CoordinateConverter.visibleFrameInAX(at: currentFrame.origin)
            let (clamped, squeezeDelta) = self.applyClamp(
                element: activeWindow.element, windowID: activeWindow.id,
                frame: currentFrame, visibleFrame: visibleFrame,
                existingSqueezeDelta: existingSqueeze
            )
            guard clamped != group.frame else {
                // Frame is already correct. Clear suppression so if the app
                // reverts position after this point, handleWindowMoved fires
                // immediately and re-pushes without waiting for the deadline.
                self.expectedFrames.removeValue(forKey: activeWindow.id)
                return
            }

            group.frame = clamped
            group.tabBarSqueezeDelta = squeezeDelta
            let others = group.visibleWindows.filter { $0.id != activeWindow.id }
            self.setExpectedFrame(clamped, for: others.map(\.id))
            for window in others {
                AccessibilityHelper.setFrameAsync(of: window.element, to: clamped)
            }
            panel.positionBound(above: clamped, isVisuallyMaximized: self.isGroupMaximized(group).0)
            panel.orderAbove(windowID: activeWindow.id)
            self.evaluateAutoCapture()
        }
        resyncWorkItems[groupID] = resync
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: resync)
    }

    func handleWindowFocused(pid: pid_t, element: AXUIElement) {
        guard let windowID = AccessibilityHelper.windowID(for: element) else { return }
        applyWindowFocus(pid: pid, windowID: windowID, settled: false)
    }

    // AX focus notifications can be missed entirely. Only query an app
    // that has a possible inactive tab, and keep slow AX calls off main.
    func scheduleFocusRecovery() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  self.needsFocusRecoveryCheck(frontmostPID: pid) else {
                self.scheduleFocusRecovery()
                return
            }
            let generation = self.focusDrivenPanelOrderGeneration
            DispatchQueue.global(qos: .utility).async {
                let id = AccessibilityHelper.focusedWindowElement(forAppPID: pid)
                    .flatMap { AccessibilityHelper.windowID(for: $0) }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    defer { self.scheduleFocusRecovery() }
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                          let id else { return }
                    self.recoverMissedFocus(windowID: id, generation: generation)
                }
            }
        }
    }

    func needsFocusRecoveryCheck(frontmostPID: pid_t) -> Bool {
        guard !switcherController.isActive, !isCommitEchoSuppressionActive else { return false }
        return groupManager.groups.contains { group in
            guard !group.isCycling, let active = group.activeWindow else { return false }
            return group.windows.contains {
                $0.ownerPID == frontmostPID && $0.id != active.id && !$0.isFullscreened && !$0.isSeparator
            }
        }
    }

    func recoverMissedFocus(windowID: CGWindowID, generation: UInt64) {
        guard generation == focusDrivenPanelOrderGeneration,
              let group = ownerGroup(for: windowID, source: "focusRecovery"),
              let activeID = group.activeWindow?.id,
              let focused = settledFocusCorrection(in: group, eventWindowID: activeID, focusedWindowID: windowID)
        else { return }
        applyWindowFocus(pid: focused.ownerPID, windowID: focused.id, settled: true)
    }

    func settledFocusCorrection(
        in group: TabGroup, eventWindowID: CGWindowID, focusedWindowID: @autoclosure () -> CGWindowID?
    ) -> WindowInfo? {
        guard !switcherController.isActive, !isCommitEchoSuppressionActive, !group.isCycling,
              group.activeWindow?.id == eventWindowID, group.windows.count > 1,
              let focusedID = focusedWindowID(), focusedID != eventWindowID,
              let window = group.windows.first(where: { $0.id == focusedID }), !window.isFullscreened,
              ownerGroup(for: focusedID, source: "settledFocus") === group else { return nil }
        return window
    }

    // AX reports changes to an app's own focused window even after the
    // switcher has activated another app. Keep the frontmost tab selected.
    static func isOutgoingAppFocus(
        eventPID: pid_t, selectedPID: pid_t?, frontmostPID: pid_t?
    ) -> Bool {
        guard let frontmostPID else { return false }
        return selectedPID == frontmostPID && eventPID != frontmostPID
    }

    private func applyWindowFocus(pid: pid_t, windowID: CGWindowID, settled: Bool) {
        guard let group = ownerGroup(for: windowID, source: "windowFocused"),
              let panel = tabBarPanels[group.id] else { return }
        if Self.isOutgoingAppFocus(
            eventPID: pid, selectedPID: group.activeWindow?.ownerPID,
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
        ) {
            Logger.log("[FOCUSDBG] ignored outgoing app focus pid=\(pid) window=\(windowID)")
            return
        }
        let eventID = nextFocusDiagnosticSequence()

        // Don't let a fullscreened window become the active tab —
        // it would confuse frame sync since it's on a different Space.
        if let w = group.windows.first(where: { $0.id == windowID }), w.isFullscreened { return }

        // During an active switcher session or commit-echo suppression,
        // don't let OS focus events mutate group state — the switcher
        // owns the selection, and post-commit events are echoes of our
        // own raiseWindow/activate calls.
        let commitEchoSuppressed = shouldSuppressCommitEcho(for: windowID)
        let suppressGroupState = switcherController.isActive || commitEchoSuppressed
        Logger.log("[FOCUSDBG] event=\(eventID) type=windowFocused pid=\(pid) window=\(windowID) group=\(group.id) switcherActive=\(switcherController.isActive) commitEchoSuppressed=\(commitEchoSuppressed) suppressGroupState=\(suppressGroupState) lastActiveGroup=\(lastActiveGroupID?.uuidString ?? "nil")")
        if !suppressGroupState {
            recordGlobalActivation(.groupWindow(groupID: group.id, windowID: windowID))
            let previousID = group.activeWindow?.id
            if previousID != windowID {
                Logger.log("[DEBUG] handleWindowFocused: switching \(previousID.map(String.init) ?? "nil") → \(windowID) (pid=\(pid))")
            }
            group.switchTo(windowID: windowID)
            promoteWindowOwnership(windowID: windowID, group: group)
            if !group.isCycling {
                group.recordFocus(windowID: windowID)
            }
            if group.displayMode == .fullscreen,
               let window = group.windows.first(where: { $0.id == windowID }),
               let screen = screenForWindow(window) {
                group.fullscreenState?.screenIdentity = screenIdentity(for: screen)
                syncFullscreenGroupWindows(group, preferredScreen: screen)
            }
            evaluateAutoCapture()
        }

        guard shouldProcessFocusDrivenPanelOrdering(for: windowID, source: "windowFocused#\(eventID)") else {
            Logger.log("[FOCUSDBG] event=\(eventID) type=windowFocused panelOrdering=skipped window=\(windowID)")
            return
        }

        // Don't drag the group's panel to a different space — the window is about
        // to be ejected by the space-change handler and will get its own group.
        if group.spaceID == 0 || SpaceUtils.spaceID(for: windowID) == group.spaceID {
            movePanelToWindowSpace(panel, windowID: windowID)
        }
        if group.displayMode == .fullscreen {
            refreshPanelPlacement(for: group, panel: panel, relativeTo: windowID, orderFront: false)
        }
        Logger.log("[FOCUSDBG] event=\(eventID) type=windowFocused panelOrdering=apply window=\(windowID)")
        if settled {
            invalidateDeferredFocusPanelOrdering(reason: "settledFocus")
            panel.orderAbove(windowID: windowID)
            onFocusPanelOrdered?(windowID)
        } else {
            orderPanelAboveFromFocusEvent(panel, windowID: windowID, source: "windowFocused#\(eventID)")
        }
    }

    func handleWindowDestroyed(_ windowID: CGWindowID) {
        mruTracker.removeWindow(windowID)
        let containingGroups = groupManager.groups(for: windowID)
        guard !containingGroups.isEmpty,
              let representativeWindow = containingGroups
                .compactMap({ group in group.windows.first(where: { $0.id == windowID }) })
                .first else { return }

        scheduleQuitOwningAppIfNeeded(afterClosing: representativeWindow)

        Logger.log("[DEBUG] handleWindowDestroyed: windowID=\(windowID), stillExists=\(AccessibilityHelper.windowExists(id: windowID)), groups=\(containingGroups.count)")

        windowObserver.handleDestroyedWindow(
            pid: representativeWindow.ownerPID,
            elementHash: CFHash(representativeWindow.element)
        )

        if AccessibilityHelper.windowExists(id: windowID) {
            // AXUIElement was destroyed but the window is still on-screen.
            // This can happen when apps recreate their AX hierarchy (e.g. web
            // browsers during navigation). Try to re-acquire a fresh element.
            let newElements = AccessibilityHelper.windowElements(for: representativeWindow.ownerPID)
            if let newElement = newElements.first(where: { AccessibilityHelper.windowID(for: $0) == windowID }) {
                setWindowElement(newElement, for: windowID)
                if let refreshedWindow = groupManager.groups(for: windowID)
                    .compactMap({ group in group.windows.first(where: { $0.id == windowID }) })
                    .first {
                    beginObservingWindowIfNeeded(refreshedWindow)
                }
                return
            }
            // Window is in CGWindowList but has no AX element — likely the
            // macOS close animation is still running. Fall through to remove.
            Logger.log("[DEBUG] handleWindowDestroyed: windowID=\(windowID) on-screen but no AX element, removing")
        }

        expectedFrames.removeValue(forKey: windowID)
        removeWindowFromAllGroups(windowID: windowID)
        evaluateAutoCapture()
    }

    func handleTitleChanged(_ windowID: CGWindowID) {
        let containingGroups = groupManager.groups(for: windowID)
        guard !containingGroups.isEmpty,
              let representativeWindow = containingGroups
                .compactMap({ group in group.windows.first(where: { $0.id == windowID }) })
                .first,
              let newTitle = AccessibilityHelper.getTitle(of: representativeWindow.element) else { return }
        for group in containingGroups {
            _ = groupManager.updateWindowTitle(withID: windowID, in: group, to: newTitle)
        }
    }

    func resolveActivatedWindowID(
        forAppPID pid: pid_t,
        fallbackCurrentSpaceWindows: [WindowInfo]? = nil,
        fallbackCachedWindows: [WindowInfo]? = nil
    ) -> CGWindowID? {
        if let windowElement = AccessibilityHelper.focusedWindowElement(forAppPID: pid),
           let windowID = AccessibilityHelper.windowID(for: windowElement) {
            return windowID
        }

        let currentSpaceWindows = fallbackCurrentSpaceWindows ?? WindowDiscovery.currentSpace()
        if let frontmostForPID = currentSpaceWindows.first(where: { $0.ownerPID == pid }) {
            return frontmostForPID.id
        }

        let cachedWindows = fallbackCachedWindows ?? windowInventory.cachedAllSpacesWindows
        return cachedWindows.first(where: { $0.ownerPID == pid })?.id
    }

    func scheduleAppActivationRetry(app: NSRunningApplication, attempt: Int) {
        guard attempt < Self.externalActivationRetryDelays.count else {
            pendingActivationRetryToken = nil
            pendingActivationRetryWorkItem = nil
            return
        }
        let token = UUID()
        let delay = Self.externalActivationRetryDelays[attempt]
        pendingActivationRetryWorkItem?.cancel()
        pendingActivationRetryToken = token
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pendingActivationRetryToken == token else { return }
            self.handleResolvedAppActivation(app: app, retryAttempt: attempt + 1)
        }
        pendingActivationRetryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func handleResolvedAppActivation(app: NSRunningApplication, retryAttempt: Int) {
        let pid = app.processIdentifier
        guard let windowID = resolveActivatedWindowID(forAppPID: pid) else {
            Logger.log("[FOCUSDBG] appActivated unresolved app=\(app.localizedName ?? "?") pid=\(pid) attempt=\(retryAttempt)")
            scheduleAppActivationRetry(app: app, attempt: retryAttempt)
            return
        }

        pendingActivationRetryWorkItem?.cancel()
        pendingActivationRetryWorkItem = nil
        pendingActivationRetryToken = nil

        windowInventory.refreshAsync()
        let eventID = nextFocusDiagnosticSequence()

        let commitEchoSuppressed = shouldSuppressCommitEcho(for: windowID)
        let suppressGroupState = switcherController.isActive || commitEchoSuppressed
        Logger.log("[FOCUSDBG] event=\(eventID) type=appActivated app=\(app.localizedName ?? "?") pid=\(pid) window=\(windowID) switcherActive=\(switcherController.isActive) commitEchoSuppressed=\(commitEchoSuppressed) suppressGroupState=\(suppressGroupState) lastActiveGroup=\(lastActiveGroupID?.uuidString ?? "nil") retryAttempt=\(retryAttempt)")

        // Record MRU for external app/window activation even if group-state
        // mutations are suppressed by commit-echo handling.
        if !switcherController.isActive {
            if let group = ownerGroup(for: windowID, source: "appActivated-mru") {
                recordGlobalActivation(.groupWindow(groupID: group.id, windowID: windowID))
            } else {
                recordGlobalActivation(.window(windowID))
            }
        }

        if !commitEchoSuppressed && !switcherController.isActive {
            noteRecentExternalActivation(windowID: windowID)
        }

        // Group state updates
        guard let group = ownerGroup(for: windowID, source: "appActivated"),
              let panel = tabBarPanels[group.id] else { return }

        // Don't let a fullscreened window become the active tab
        if let w = group.windows.first(where: { $0.id == windowID }), w.isFullscreened { return }

        if !suppressGroupState {
            let previousID = group.activeWindow?.id
            if previousID != windowID {
                Logger.log("[DEBUG] handleAppActivated: switching \(previousID.map(String.init) ?? "nil") → \(windowID) (app=\(app.localizedName ?? "?"), pid=\(pid))")
            }
            group.switchTo(windowID: windowID)
            promoteWindowOwnership(windowID: windowID, group: group)
            if !group.isCycling {
                group.recordFocus(windowID: windowID)
            }
            if group.displayMode == .fullscreen,
               let window = group.windows.first(where: { $0.id == windowID }),
               let screen = screenForWindow(window) {
                group.fullscreenState?.screenIdentity = screenIdentity(for: screen)
                syncFullscreenGroupWindows(group, preferredScreen: screen)
            }
            evaluateAutoCapture()
        }

        guard shouldProcessFocusDrivenPanelOrdering(for: windowID, source: "appActivated#\(eventID)") else {
            Logger.log("[FOCUSDBG] event=\(eventID) type=appActivated panelOrdering=skipped window=\(windowID)")
            return
        }

        if group.spaceID == 0 || SpaceUtils.spaceID(for: windowID) == group.spaceID {
            movePanelToWindowSpace(panel, windowID: windowID)
        }
        if group.displayMode == .fullscreen {
            refreshPanelPlacement(for: group, panel: panel, relativeTo: windowID, orderFront: false)
        }
        Logger.log("[FOCUSDBG] event=\(eventID) type=appActivated panelOrdering=apply window=\(windowID)")
        orderPanelAboveFromFocusEvent(panel, windowID: windowID, source: "appActivated#\(eventID)")
    }

    @objc func handleAppActivated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        pendingActivationRetryWorkItem?.cancel()
        pendingActivationRetryWorkItem = nil
        pendingActivationRetryToken = nil
        handleResolvedAppActivation(app: app, retryAttempt: 0)
    }

    // MARK: - Space Change Handler

    /// Debounce space-change handling so the animation settles before we query window spaces.
    func scheduleSpaceChangeCheck() {
        spaceChangeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.handleSpaceChanged()
        }
        spaceChangeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func handleSpaceChanged() {
        struct StrayInfo {
            let window: WindowInfo
            let frame: CGRect
            let squeezeDelta: CGFloat
        }
        var straysToRegroup: [StrayInfo] = []

        for group in groupManager.groups {
            guard group.spaceID != 0 else { continue }
            let spaceMap = SpaceUtils.spaceIDs(for: group.managedWindows.map(\.id))

            // If all windows report the same new space, the space ID was reassigned
            // (or a single-tab group was moved). Update the stored ID, don't eject.
            let reportedSpaces = Set(spaceMap.values)
            if reportedSpaces.count == 1,
               let newSpace = reportedSpaces.first,
               newSpace != group.spaceID,
               spaceMap.count == group.managedWindowCount {
                Logger.log("[SPACE] Updating group \(group.id) spaceID \(group.spaceID) → \(newSpace) (all windows moved together)")
                group.spaceID = newSpace
                if let panel = tabBarPanels[group.id], let activeWindow = group.activeWindow {
                    movePanelToWindowSpace(panel, windowID: activeWindow.id)
                }
                continue
            }

            // Find windows whose space differs from the group's space.
            // Windows where the query returned nil are NOT marked stray — the window
            // server may not have settled yet, or the window is mid-transition.
            let strayIDs = group.managedWindows.compactMap { window -> CGWindowID? in
                guard !window.isFullscreened else { return nil }
                guard let windowSpace = spaceMap[window.id],
                      windowSpace != group.spaceID else { return nil }
                return window.id
            }
            guard !strayIDs.isEmpty else { continue }
            Logger.log("[SPACE] Ejecting \(strayIDs.count) stray windows from group \(group.id): \(strayIDs)")

            guard let panel = tabBarPanels[group.id] else { continue }

            let groupFrame = group.frame
            let groupSqueezeDelta = group.tabBarSqueezeDelta
            let strayWindows = group.managedWindows.filter { strayIDs.contains($0.id) }

            for window in strayWindows {
                expectedFrames.removeValue(forKey: window.id)

                // Window will get its own tab bar — keep the squeezed frame
                straysToRegroup.append(StrayInfo(
                    window: window,
                    frame: groupFrame,
                    squeezeDelta: groupSqueezeDelta
                ))
            }

            groupManager.releaseWindows(withIDs: Set(strayIDs), from: group)
            for window in strayWindows {
                stopObservingWindowIfUnused(window)
            }

            if !groupManager.groups.contains(where: { $0.id == group.id }) {
                handleGroupDissolution(group: group, panel: panel)
            } else if let newActive = group.activeWindow {
                // Ensure the panel is on the group's space — a focus event that
                // fired before this handler may have dragged it to the stray's space.
                movePanelToWindowSpace(panel, windowID: newActive.id)
                bringTabToFront(newActive, in: group)
            }
        }

        // Create new single-tab groups for ejected windows on their new space
        for stray in straysToRegroup {
            Logger.log("[SPACE] Creating solo group for ejected window \(stray.window.id)")
            setupGroup(with: [stray.window], frame: stray.frame, squeezeDelta: stray.squeezeDelta)
        }

        evaluateAutoCapture()
    }

    // MARK: - Fullscreen Restoration

    func handleFullscreenExit(windowID: CGWindowID, group: TabGroup) {
        guard let panel = tabBarPanels[group.id],
              group.windows.contains(where: { $0.id == windowID }) else { return }

        Logger.log("[FULLSCREEN] Window \(windowID) exited fullscreen in group \(group.id)")
        setWindowFullscreenState(false, for: windowID)

        // Make this the active tab immediately so the tab bar updates
        group.switchTo(windowID: windowID)
        group.recordFocus(windowID: windowID)
        promoteWindowOwnership(windowID: windowID, group: group)

        // Ensure tab bar is visible (it may have been hidden if all were fullscreened)
        if group.displayMode == .fullscreen {
            refreshPanelPlacement(for: group, panel: panel, relativeTo: windowID)
            pushWindowBelowFullscreenBarIfNeeded(group.windows.first(where: { $0.id == windowID })!, in: group)
            bringTabToFront(group.windows.first(where: { $0.id == windowID })!, in: group)
            return
        }

        let maximized = isGroupMaximized(group).0
        panel.positionBound(above: group.frame, isVisuallyMaximized: maximized)
        panel.show(above: group.frame, windowID: windowID, isMaximized: maximized)

        // Delay frame restoration — macOS fullscreen exit animation takes ~0.7s.
        // Setting the frame immediately fights the animation and looks janky.
        let groupID = group.id
        let targetFrame = group.frame
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self,
                  let group = self.groupManager.groups.first(where: { $0.id == groupID }),
                  let idx = group.windows.firstIndex(where: { $0.id == windowID }),
                  idx < group.windows.count,
                  !group.windows[idx].isFullscreened else { return }

            let element = group.windows[idx].element
            self.setExpectedFrame(targetFrame, for: [windowID])
            AccessibilityHelper.setFrameAsync(of: element, to: targetFrame)
            self.bringTabToFront(group.windows[idx], in: group)
        }
    }
}
