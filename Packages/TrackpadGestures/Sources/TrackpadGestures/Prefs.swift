import Foundation
import TrackpadGesturesCore

/// UserDefaults-backed settings for the trackpad gestures. They live in the
/// host app's own defaults domain, so every key has the `tg.` prefix to stay
/// clear of the app's other settings.
public enum TrackpadGesturesSettings {
    public enum Key {
        public static let enabled = "tg.enabled"
        public static let sensitivity = "tg.swipeThreshold"
        public static let gap = "tg.windowGap"
        public static let matchSystemMargins = "tg.matchSystemMargins"
        public static let titlebarHeight = "tg.titlebarHeight"
        public static let haptics = "tg.haptics"
        public static let showPreview = "tg.showPreview"
        public static let chainTimeout = "tg.chainTimeout"
        public static let activateAfterSnap = "tg.activateAfterSnap"
        public static let excludedApps = "tg.excludedApps"
        public static let gestureCount = "tg.gestureCount"
        public static let grid = "tg.grid"
        public static let menubarGestures = "tg.menubarGestures"
        public static let pinchGestures = "tg.pinchGestures"
        public static let doubleTapGesture = "tg.doubleTapGesture"
        public static let stageManagerOffset = "tg.stageManagerOffset"
        public static let upFillsAlmost = "tg.upFillsAlmost"
        public static let dockGestures = "tg.dockGestures"
        public static let showTooltip = "tg.showTooltip"
        public static let tooltipSize = "tg.tooltipSize"
        public static let hideCursor = "tg.hideCursor"
        public static let dragToUnsnap = "tg.dragToUnsnap"
        public static let spaceGestures = "tg.spaceGestures"
    }

    /// Apps whose windows never react to gestures: system overlays that have
    /// title-bar-like regions, plus notch utilities.
    public static let defaultExcluded = [
        "com.apple.controlcenter",
        "com.apple.CharacterPaletteIM",
        "com.apple.PIPAgent",
        "com.apple.Spotlight",
        "com.apple.MenuBarAgent",
        "com.apple.notificationcenterui",
        "com.apple.ScreenContinuity",
        "lo.cafe.NotchNook",
        "lo.cafe.NotchNook-setapp",
    ].joined(separator: "\n")

    /// Defaults match the window-gesture behaviour Franklin used before:
    /// 2×2 grid, fill on swipe up, live tooltip with the pointer hidden,
    /// no activation after a snap, tiling margins taken from macOS.
    public static let defaults: [String: Any] = [
        Key.enabled: true,
        Key.sensitivity: 45.0,
        Key.gap: 0.0,
        Key.matchSystemMargins: true,
        Key.titlebarHeight: 40.0,
        Key.haptics: true,
        Key.showPreview: true,
        Key.chainTimeout: 1.0,
        Key.activateAfterSnap: false,
        Key.excludedApps: defaultExcluded,
        Key.gestureCount: 0,
        Key.grid: Grid.halves.rawValue,
        Key.upFillsAlmost: false,
        Key.dockGestures: true,
        Key.showTooltip: true,
        Key.tooltipSize: 5.0,
        Key.hideCursor: true,
        Key.dragToUnsnap: true,
        Key.menubarGestures: true,
        Key.pinchGestures: true,
        Key.doubleTapGesture: true,
        Key.spaceGestures: true,
        Key.stageManagerOffset: 120.0,
    ]

    public static func registerDefaults() {
        UserDefaults.standard.register(defaults: defaults)
    }
}

typealias Prefs = TrackpadGesturesPrefs

/// Typed, read-only view of the settings, read on every gesture.
enum TrackpadGesturesPrefs {
    typealias Key = TrackpadGesturesSettings.Key

    private static var d: UserDefaults { .standard }
    static var enabled: Bool { d.bool(forKey: Key.enabled) }
    static var sensitivity: CGFloat { CGFloat(d.double(forKey: Key.sensitivity)) }
    static var titlebarHeight: CGFloat { CGFloat(d.double(forKey: Key.titlebarHeight)) }
    static var haptics: Bool { d.bool(forKey: Key.haptics) }
    static var showPreview: Bool { d.bool(forKey: Key.showPreview) }
    static var chainTimeout: TimeInterval { d.double(forKey: Key.chainTimeout) }
    static var activateAfterSnap: Bool { d.bool(forKey: Key.activateAfterSnap) }
    static var menubarGestures: Bool { d.bool(forKey: Key.menubarGestures) }
    static var pinchGestures: Bool { d.bool(forKey: Key.pinchGestures) }
    static var doubleTapGesture: Bool { d.bool(forKey: Key.doubleTapGesture) }
    static var spaceGestures: Bool { d.bool(forKey: Key.spaceGestures) }
    static var stageManagerOffset: CGFloat { CGFloat(d.double(forKey: Key.stageManagerOffset)) }
    static var grid: Grid { Grid(stored: d.string(forKey: Key.grid)) }
    static var upFillsAlmost: Bool { d.bool(forKey: Key.upFillsAlmost) }
    static var dockGestures: Bool { d.bool(forKey: Key.dockGestures) }
    static var showTooltip: Bool { d.bool(forKey: Key.showTooltip) }
    static var hideCursor: Bool { d.bool(forKey: Key.hideCursor) }
    static var dragToUnsnap: Bool { d.bool(forKey: Key.dragToUnsnap) }
    /// 1...10, 5 is the normal size.
    static var tooltipScale: CGFloat {
        let size = d.double(forKey: Key.tooltipSize)
        return CGFloat(min(max(size, 1), 10)) / 5 * 0.5 + 0.5
    }

    /// Gap between snapped windows: the custom value, or macOS's own tiling
    /// margin when "Match macOS tiling margins" is on.
    static var gap: CGFloat {
        if d.bool(forKey: Key.matchSystemMargins) { return SystemState.tiledWindowMarginsEnabled ? 8 : 0 }
        return CGFloat(d.double(forKey: Key.gap))
    }

    private static var excludedCache: (raw: String, set: Set<String>) = ("\u{0}", [])

    /// Parsed once per change of the underlying setting (checked on every gesture),
    /// plus the host app's own excluded apps.
    static var excludedApps: Set<String> {
        let raw = d.string(forKey: Key.excludedApps) ?? ""
        if raw != excludedCache.raw {
            excludedCache = (raw, Set(raw
                    .split(whereSeparator: { $0 == "," || $0.isNewline })
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }))
        }
        return excludedCache.set.union(TrackpadGestureController.hostExcludedBundleIDs())
    }

    static func countGesture() { d.set(d.integer(forKey: Key.gestureCount) + 1, forKey: Key.gestureCount) }
}
