//
//  TrackpadGesturesBridge.swift
//  Loop
//
//  Connects the title-bar, Dock and menu-bar trackpad gestures
//  (Packages/TrackpadGestures) to Loop: Accessibility state, excluded apps
//  and moving windows between Mission Control spaces.
//

import AppKit
import Defaults
import Scribe
import TrackpadGestures

@Loggable
@MainActor
final class TrackpadGesturesBridge {
    static let shared = TrackpadGesturesBridge()

    private var accessibilityTask: Task<(), Never>?
    private var enabledTask: Task<(), Never>?
    private var excludedCache: (urls: [URL], ids: Set<String>) = ([], [])

    private init() {}

    func start() {
        TrackpadGesturesSettings.registerDefaults()

        TrackpadGestureController.hostExcludedBundleIDs = {
            MainActor.assumeIsolated { TrackpadGesturesBridge.shared.loopExcludedBundleIDs() }
        }
        TrackpadGestureController.moveWindowToSpace = { element, offset in
            MainActor.assumeIsolated { TrackpadGesturesBridge.moveWindow(element, spaceOffset: offset) }
        }
        TrackpadGestureController.shared.onPermissionLost = { [weak self] in
            self?.refresh()
        }

        accessibilityTask = Task { [weak self] in
            for await _ in AccessibilityManager.shared.stream(initial: true) {
                guard !Task.isCancelled else { break }
                self?.refresh()
            }
        }

        // The engine reads every other setting live; only on/off needs the taps rebuilt.
        enabledTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UserDefaults.didChangeNotification) {
                guard !Task.isCancelled else { break }
                self?.refreshIfToggled()
            }
        }
    }

    func stop() {
        accessibilityTask?.cancel()
        enabledTask?.cancel()
        TrackpadGestureController.shared.stop()
    }

    private var lastEnabled: Bool?

    private func refreshIfToggled() {
        let enabled = UserDefaults.standard.bool(forKey: TrackpadGesturesSettings.Key.enabled)
        guard enabled != lastEnabled else { return }
        refresh()
    }

    private func refresh() {
        let enabled = UserDefaults.standard.bool(forKey: TrackpadGesturesSettings.Key.enabled)
        lastEnabled = enabled
        if enabled, AccessibilityManager.shared.isGranted {
            if !TrackpadGestureController.shared.isRunning {
                let started = TrackpadGestureController.shared.start()
                log.info("Trackpad gestures \(started ? "started" : "could not start")")
            }
        } else {
            TrackpadGestureController.shared.stop()
        }
    }

    /// Bundle identifiers of the apps in Loop's Excluded Apps tab.
    private func loopExcludedBundleIDs() -> Set<String> {
        let urls = Defaults[.excludedApps]
        if urls != excludedCache.urls {
            excludedCache = (urls, Set(urls.compactMap { Bundle(url: $0)?.bundleIdentifier }))
        }
        return excludedCache.ids
    }

    // MARK: - Spaces

    /// Moves the window to the neighbouring desktop and follows it there, the
    /// way dragging a window while pressing ⌃← / ⌃→ does.
    private static func moveWindow(_ element: AXUIElement, spaceOffset offset: Int) -> Bool {
        guard #available(macOS 14.0, *), let window = try? Window(element: element) else {
            return false
        }
        guard let target = SkyLightToolBelt.desktopSpace(forWindow: window.cgWindowID, offset: offset),
              SkyLightToolBelt.moveWindow(window.cgWindowID, toSpace: target.id)
        else {
            return false
        }

        postSpaceSwitch(offset < 0 ? .left : .right)
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            await window.focus()
        }
        return true
    }

    private enum SpaceSwitch {
        case left, right

        /// Mission Control › "Move left/right a space" in com.apple.symbolichotkeys.
        var symbolicHotKeyID: String { self == .left ? "79" : "81" }
        var fallbackKeyCode: CGKeyCode { self == .left ? 123 : 124 }
    }

    /// Posts the user's own "Move left/right a space" shortcut. Posting a key
    /// event never intercepts or delays anyone else's keys.
    private static func postSpaceSwitch(_ direction: SpaceSwitch) {
        var keyCode = direction.fallbackKeyCode
        var flags: CGEventFlags = [.maskControl, .maskSecondaryFn]

        if let hotkeys = UserDefaults(suiteName: "com.apple.symbolichotkeys")?
            .dictionary(forKey: "AppleSymbolicHotKeys"),
            let entry = hotkeys[direction.symbolicHotKeyID] as? [String: Any],
            (entry["enabled"] as? Bool) ?? true,
            let value = entry["value"] as? [String: Any],
            let parameters = value["parameters"] as? [Int], parameters.count == 3 {
            keyCode = CGKeyCode(parameters[1])
            flags = CGEventFlags(rawValue: UInt64(parameters[2]))
        }

        let source = CGEventSource(stateID: .hidSystemState)
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown) else { continue }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }
}
