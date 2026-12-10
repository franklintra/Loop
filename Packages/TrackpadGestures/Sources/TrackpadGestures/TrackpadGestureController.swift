import AppKit
import ApplicationServices
import TrackpadGesturesCore

/// Public entry point used by the host app.
///
/// Input safety: the only active event tap covers scroll, magnify and smart
/// magnify events. Key events are never tapped, so a slow or stuck gesture
/// handler can never swallow keystrokes. Scroll events are only consumed for a
/// gesture that started on a title bar, a Dock icon or the menu bar. If the
/// system disables the tap (timeout or user input), the tap is re-enabled at
/// once; events in between simply pass through untouched.
public final class TrackpadGestureController {
    public static let shared = TrackpadGestureController()

    /// Moves a window to the space `offset` steps away (-1 left, +1 right).
    /// Returns false when there is no space in that direction.
    public static var moveWindowToSpace: ((AXUIElement, Int) -> Bool)?

    /// Bundle identifiers the host app excludes on its own.
    public static var hostExcludedBundleIDs: () -> Set<String> = { [] }

    private let wm = WindowManager()
    private lazy var engine = GestureEngine(windowManager: wm)

    private init() {
        TrackpadGesturesSettings.registerDefaults()
    }

    /// The tap exists and is enabled.
    public var isRunning: Bool { engine.isRunning }

    /// Called on the main thread when Accessibility access disappears.
    public var onPermissionLost: (() -> Void)? {
        get { engine.onPermissionLost }
        set { engine.onPermissionLost = newValue }
    }

    /// Creates the event taps. Needs Accessibility access; returns false without it.
    @discardableResult
    public func start() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        if engine.hasTap, !engine.isRunning { engine.stop() }
        return engine.start()
    }

    /// Removes the event taps.
    public func stop() {
        engine.stop()
    }
}
