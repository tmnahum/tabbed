import ApplicationServices
import AppKit

/// Watches grouped windows for AX notifications (move, resize, focus, close, title).
///
/// Lifetime requirement: This object must outlive all registered AXObservers.
/// It uses `Unmanaged.passUnretained(self)` as the observer context, so
/// deallocating it while observers are active would cause a use-after-free.
/// In practice, AppDelegate owns this as a `let` property for the process lifetime.
class WindowObserver {
    private var observers: [pid_t: AXObserver] = [:]
    /// Track how many grouped windows exist per PID so we can clean up
    /// the app-level focus observer when the last one is ungrouped.
    private var windowCountPerPID: [pid_t: Int] = [:]
    /// Cache AXUIElement → CGWindowID so we can identify windows during
    /// kAXUIElementDestroyedNotification when the element may be invalid.
    /// Key is the CFHash of the AXUIElement.
    private var elementToWindowID: [CFHashCode: CGWindowID] = [:]
    /// Real windows currently registered for AX notifications.
    private var observedWindowIDs: Set<CGWindowID> = []
    /// Kernel exit watch per PID. NSWorkspace termination and AX destroy
    /// notifications are both missed for some apps, which would strand their tabs.
    private var exitSources: [pid_t: DispatchSourceProcess] = [:]

    var onWindowMoved: ((CGWindowID) -> Void)?
    var onWindowResized: ((CGWindowID) -> Void)?
    var onWindowFocused: ((pid_t, AXUIElement) -> Void)?
    var onWindowDestroyed: ((CGWindowID) -> Void)?
    var onTitleChanged: ((CGWindowID) -> Void)?
    /// Fired on the main queue when a process owning observed windows exits.
    var onProcessExited: ((pid_t) -> Void)?

    func isObserving(windowID: CGWindowID) -> Bool {
        observedWindowIDs.contains(windowID)
    }

    func observe(window: WindowInfo) {
        guard !window.isSeparator else { return }
        guard !observedWindowIDs.contains(window.id) else { return }

        let pid = window.ownerPID
        watchForExit(of: pid)

        if observers[pid] == nil {
            let callback: AXObserverCallback = { _, element, notification, refcon in
                guard let refcon else { return }
                let observer = Unmanaged<WindowObserver>.fromOpaque(refcon).takeUnretainedValue()
                observer.handleNotification(element: element, notification: notification as String)
            }

            guard let observer = AccessibilityHelper.createObserver(for: pid, callback: callback) else { return }
            observers[pid] = observer

            // Observe app-level focus change
            let appElement = AccessibilityHelper.appElement(for: pid)
            let context = Unmanaged.passUnretained(self).toOpaque()
            AccessibilityHelper.addNotification(
                observer: observer,
                element: appElement,
                notification: kAXFocusedWindowChangedNotification as String,
                context: context
            )
        }

        guard let observer = observers[pid] else { return }
        observedWindowIDs.insert(window.id)
        let context = Unmanaged.passUnretained(self).toOpaque()

        let notifications = [
            kAXMovedNotification as String,
            kAXResizedNotification as String,
            kAXUIElementDestroyedNotification as String,
            kAXTitleChangedNotification as String,
        ]

        for notification in notifications {
            AccessibilityHelper.addNotification(
                observer: observer,
                element: window.element,
                notification: notification,
                context: context
            )
        }

        // Cache the element → windowID mapping for destroy notifications
        let elementHash = CFHash(window.element)
        elementToWindowID[elementHash] = window.id

        windowCountPerPID[pid, default: 0] += 1
    }

    func stopObserving(window: WindowInfo) {
        guard !window.isSeparator else { return }
        guard observedWindowIDs.remove(window.id) != nil else { return }

        let pid = window.ownerPID
        guard let observer = observers[pid] else { return }

        let notifications = [
            kAXMovedNotification as String,
            kAXResizedNotification as String,
            kAXUIElementDestroyedNotification as String,
            kAXTitleChangedNotification as String,
        ]

        for notification in notifications {
            AccessibilityHelper.removeNotification(
                observer: observer,
                element: window.element,
                notification: notification
            )
        }

        elementToWindowID.removeValue(forKey: CFHash(window.element))
        windowCountPerPID[pid, default: 0] -= 1

        // If no more grouped windows for this PID, clean up the observer entirely
        if windowCountPerPID[pid, default: 0] <= 0 {
            windowCountPerPID.removeValue(forKey: pid)
            stopWatchingForExit(of: pid)
            let appElement = AccessibilityHelper.appElement(for: pid)
            AccessibilityHelper.removeNotification(
                observer: observer,
                element: appElement,
                notification: kAXFocusedWindowChangedNotification as String
            )
            AccessibilityHelper.removeObserver(observer)
            observers.removeValue(forKey: pid)
        }
    }

    /// Called when a window is destroyed — the AXUIElement is already invalid,
    /// so we only do bookkeeping (no AXObserverRemoveNotification calls,
    /// since the system auto-cleans notifications for destroyed elements).
    func handleDestroyedWindow(pid: pid_t, elementHash: CFHashCode) {
        if let windowID = elementToWindowID.removeValue(forKey: elementHash) {
            observedWindowIDs.remove(windowID)
        }
        windowCountPerPID[pid, default: 0] -= 1

        if windowCountPerPID[pid, default: 0] <= 0 {
            windowCountPerPID.removeValue(forKey: pid)
            stopWatchingForExit(of: pid)
            if let observer = observers.removeValue(forKey: pid) {
                let appElement = AccessibilityHelper.appElement(for: pid)
                AccessibilityHelper.removeNotification(
                    observer: observer,
                    element: appElement,
                    notification: kAXFocusedWindowChangedNotification as String
                )
                AccessibilityHelper.removeObserver(observer)
            }
        }
    }

    func stopAll() {
        for (_, observer) in observers {
            AccessibilityHelper.removeObserver(observer)
        }
        observers.removeAll()
        exitSources.values.forEach { $0.cancel() }
        exitSources.removeAll()
        windowCountPerPID.removeAll()
        elementToWindowID.removeAll()
        observedWindowIDs.removeAll()
    }

    /// Also fires if the process is already gone when the watch starts.
    private func watchForExit(of pid: pid_t) {
        guard pid > 0, exitSources[pid] == nil else { return }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.stopWatchingForExit(of: pid)
            self.onProcessExited?(pid)
        }
        exitSources[pid] = source
        source.resume()
    }

    private func stopWatchingForExit(of pid: pid_t) {
        exitSources.removeValue(forKey: pid)?.cancel()
    }

    private func handleNotification(element: AXUIElement, notification: String) {
        if notification == kAXFocusedWindowChangedNotification as String {
            var pid: pid_t = 0
            AXUIElementGetPid(element, &pid)

            // The element might be the focused window itself or the app element.
            // Try to get window ID first — if that works, it's a window element.
            if AccessibilityHelper.windowID(for: element) != nil {
                onWindowFocused?(pid, element)
            } else {
                // Element is the app — query for the focused window.
                if let windowElement = AccessibilityHelper.focusedWindowElement(for: element) {
                    onWindowFocused?(pid, windowElement)
                }
            }
            return
        }

        // For destroy notifications, the element may already be invalid.
        // Use cached mapping first, fall back to live query.
        let elementHash = CFHash(element)
        let windowID: CGWindowID
        if let cached = elementToWindowID[elementHash] {
            windowID = cached
        } else if let live = AccessibilityHelper.windowID(for: element) {
            windowID = live
        } else {
            return
        }

        switch notification {
        case kAXMovedNotification as String:
            onWindowMoved?(windowID)
        case kAXResizedNotification as String:
            onWindowResized?(windowID)
        case kAXUIElementDestroyedNotification as String:
            onWindowDestroyed?(windowID)
        case kAXTitleChangedNotification as String:
            onTitleChanged?(windowID)
        default:
            break
        }
    }
}
