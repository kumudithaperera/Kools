import AppKit
import KoolsCore
import os

/// Quits chosen apps when their last window closes. Watches each running
/// chosen app's windows through Accessibility and, half a second after one
/// closes or focus moves, quits the app if `QuitOnClose.shouldQuit` agrees.
/// Apps quit the normal way, so unsaved documents still ask first.
@MainActor
final class QuitOnCloseService {
    private static let log = Logger(subsystem: "local.kools", category: "quit-on-close")

    private var active = false
    private var rule = QuitOnClose.Rule()
    private var watchers: [pid_t: WindowWatcher] = [:]
    private var pendingChecks: [pid_t: Task<Void, Never>] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    /// Failed watcher attempts per app. An app still launching refuses
    /// Accessibility observers for a while, so a failed one is retried.
    private var watcherFailures: [pid_t: Int] = [:]
    private var retryTask: Task<Void, Never>?
    private static let maxWatcherAttempts = 15

    func update(active: Bool, rule: QuitOnClose.Rule) {
        self.rule = rule
        if active != self.active {
            self.active = active
            active ? start() : stop()
        } else if active {
            syncWatchers()
        }
    }

    private func start() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // A new app needs a moment before Accessibility can see it.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    self?.syncWatchers()
                }
            })
        }
        // Activating an app is a fresh chance to watch it: it has finished
        // launching, or its activation policy has changed since.
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self else { return }
                if let pid { self.watcherFailures[pid] = nil }
                self.syncWatchers()
                if let pid { self.watchers[pid]?.watchCurrentWindows() }
            }
        })
        // Accessibility lists only the current Space's windows, so windows on
        // other Spaces get their watch once they come into view.
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchers.values.forEach { $0.watchCurrentWindows() } }
        })
        syncWatchers()
    }

    private func stop() {
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers.removeAll()
        pendingChecks.values.forEach { $0.cancel() }
        pendingChecks.removeAll()
        retryTask?.cancel()
        retryTask = nil
        watcherFailures.removeAll()
        watchers.values.forEach { $0.invalidate() }
        watchers.removeAll()
    }

    private func syncWatchers() {
        guard active else { return }
        let wanted = NSWorkspace.shared.runningApplications.filter { app in
            guard let id = app.bundleIdentifier, !app.isTerminated, rule.includes(id) else { return false }
            // "All apps" skips background agents and Kools itself; a picked app is always watched.
            return !rule.allApps || (app.activationPolicy == .regular && id != Bundle.main.bundleIdentifier)
        }
        let wantedPIDs = Set(wanted.map(\.processIdentifier))

        for (pid, watcher) in watchers where !wantedPIDs.contains(pid) {
            watcher.invalidate()
            watchers[pid] = nil
            pendingChecks.removeValue(forKey: pid)?.cancel()
        }
        watcherFailures = watcherFailures.filter { wantedPIDs.contains($0.key) }

        var needsRetry = false
        for app in wanted where watchers[app.processIdentifier] == nil {
            let pid = app.processIdentifier
            guard watcherFailures[pid, default: 0] < Self.maxWatcherAttempts else { continue }
            if let watcher = WindowWatcher(pid: pid, onWindowsChanged: { [weak self] in self?.scheduleCheck(for: app) }) {
                watchers[pid] = watcher
                watcherFailures[pid] = nil
            } else {
                watcherFailures[pid, default: 0] += 1
                needsRetry = true
            }
        }
        if needsRetry, retryTask == nil {
            retryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                self.retryTask = nil
                self.syncWatchers()
            }
        }
    }

    /// Closing several windows at once (⌥⌘W) gives one check, not many.
    /// A busy app can fail to answer Accessibility while it closes a window,
    /// so an unanswered check is tried again a few times.
    private func scheduleCheck(for app: NSRunningApplication, attempt: Int = 0) {
        let pid = app.processIdentifier
        pendingChecks[pid]?.cancel()
        pendingChecks[pid] = Task { [weak self] in
            try? await Task.sleep(for: attempt == 0 ? .milliseconds(500) : .seconds(1))
            guard !Task.isCancelled, let self, !app.isTerminated else { return }
            self.pendingChecks[pid] = nil
            guard let axCount = Self.accessibilityWindowCount(of: pid) else {
                if attempt < 3 { self.scheduleCheck(for: app, attempt: attempt + 1) }
                return
            }
            let quit = QuitOnClose.shouldQuit(
                bundleID: app.bundleIdentifier,
                rule: self.rule,
                appIsHidden: app.isHidden,
                accessibilityWindowCount: axCount,
                serverWindows: Self.serverWindows(of: pid)
            )
            if quit {
                Self.log.notice("Quitting \(app.bundleIdentifier ?? "?", privacy: .public): last window closed")
                app.terminate()
            }
        }
    }

    /// How many windows Accessibility lists for the app on the current Space,
    /// or nil when the app does not answer. Some apps report "no value"
    /// instead of an empty list once their last window is gone.
    private static func accessibilityWindowCount(of pid: pid_t) -> Int? {
        var count: CFIndex = 0
        switch AXUIElementGetAttributeValueCount(AX.application(pid, timeout: 0.5), kAXWindowsAttribute as CFString, &count) {
        case .success: return count
        case .noValue: return 0
        default: return nil
        }
    }

    /// Every window the window server has for the app, on any Space.
    private static func serverWindows(of pid: pid_t) -> [QuitOnClose.ServerWindow] {
        let connection = WindowServer.connection()
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid,
                  let bounds = info[kCGWindowBounds as String] as? [String: Double]
            else { return nil }
            return QuitOnClose.ServerWindow(
                layer: info[kCGWindowLayer as String] as? Int ?? -1,
                width: bounds["Width"] ?? 0,
                height: bounds["Height"] ?? 0,
                alpha: info[kCGWindowAlpha as String] as? Double ?? 0,
                isOrderedIn: (info[kCGWindowNumber as String] as? Int).map {
                    WindowServer.isOrderedIn(UInt32($0), connection: connection)
                } ?? true
            )
        }
    }
}

/// Private window-server calls, looked up at run time. There is no public way
/// to tell a hidden window from one on another Space: both are off screen.
/// If a symbol is missing, every window counts as shown, so nothing extra quits.
private enum WindowServer {
    private typealias ConnectionFn = @convention(c) () -> Int32
    private typealias IsOrderedInFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<DarwinBoolean>) -> Int32

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let pointer = dlsym(handle, name)
        else { return nil }
        return unsafeBitCast(pointer, to: type)
    }

    private static let connectionFn = symbol("CGSMainConnectionID", as: ConnectionFn.self)
    private static let isOrderedInFn = symbol("CGSWindowIsOrderedIn", as: IsOrderedInFn.self)

    static func connection() -> Int32? { connectionFn?() }

    static func isOrderedIn(_ windowID: UInt32, connection: Int32?) -> Bool {
        guard let connection, let isOrderedInFn else { return true }
        var orderedIn: DarwinBoolean = true
        return isOrderedInFn(connection, windowID, &orderedIn) == 0 ? orderedIn.boolValue : true
    }
}

/// Accessibility notifications for one app: new or reshown windows get a
/// "destroyed" watch. A destroyed window, or focus moving between windows,
/// calls `onWindowsChanged`: apps that hide a closed window (Mail, VLC,
/// Electron apps) never destroy it, but focus leaves it.
@MainActor
private final class WindowWatcher {
    private let app: AXUIElement
    private let observer: AXObserver
    private let onWindowsChanged: () -> Void

    init?(pid: pid_t, onWindowsChanged: @escaping () -> Void) {
        var observer: AXObserver?
        guard AXObserverCreate(pid, windowWatcherCallback, &observer) == .success, let observer else { return nil }
        self.app = AX.application(pid)
        self.observer = observer
        self.onWindowsChanged = onWindowsChanged

        guard add(kAXWindowCreatedNotification, to: app) else { return nil }
        // Apps that hide a closed window show it again without a "window
        // created", so rescan when focus moves.
        add(kAXFocusedWindowChangedNotification, to: app)
        add(kAXMainWindowChangedNotification, to: app)
        watchCurrentWindows()
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    func invalidate() {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    @discardableResult
    private func add(_ notification: String, to element: AXUIElement) -> Bool {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let result = AXObserverAddNotification(observer, element, notification as CFString, refcon)
        return result == .success || result == .notificationAlreadyRegistered
    }

    fileprivate func received(_ notification: String, element: AXUIElement) {
        switch notification {
        case kAXWindowCreatedNotification:
            add(kAXUIElementDestroyedNotification, to: element)
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
            watchCurrentWindows()
            onWindowsChanged()
        case kAXUIElementDestroyedNotification:
            onWindowsChanged()
        default:
            break
        }
    }

    /// Already-watched windows are skipped by Accessibility, so this is safe to repeat.
    func watchCurrentWindows() {
        AX.elements(app, kAXWindowsAttribute)?.forEach { add(kAXUIElementDestroyedNotification, to: $0) }
    }
}

private func windowWatcherCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let watcher = Unmanaged<WindowWatcher>.fromOpaque(refcon).takeUnretainedValue()
    let name = notification as String
    // AX observers deliver on the run loop they were added to: the main one.
    nonisolated(unsafe) let element = element
    MainActor.assumeIsolated { watcher.received(name, element: element) }
}
