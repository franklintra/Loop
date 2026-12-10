import Foundation

/// The timing side of a swipe gesture made of several strokes (fingers lifted
/// and put back in between), kept free of timers and AppKit so it can be
/// tested with synthetic event sequences. The engine feeds it scroll deltas
/// and lifts, and runs a timer to `deadline`, when it calls `expire()`.
public struct StrokeSequence {
    /// What the engine does when the fingers lift.
    public enum LiftEffect: Equatable, Sendable {
        /// Do this now; the gesture is over.
        case finish(Outcome)
        /// Do this now; a new stroke before `deadline` may still change it.
        case apply(Outcome)
        /// Do nothing yet: `outcome` happens at `deadline` unless a new stroke
        /// changes it first (down once minimizes, down twice is the bottom half).
        case pending(Outcome)
    }

    /// Swish's decision window between two strokes of one gesture.
    public static let defaultFollowUp: TimeInterval = 0.3

    public var session: SwipeSession
    public let followUp: TimeInterval
    /// The last outcome already performed on the window.
    public private(set) var applied: Outcome = .none
    public private(set) var strokeActive = true
    /// While the fingers are lifted: until when a new stroke continues this gesture.
    public private(set) var deadline: TimeInterval?

    public init(session: SwipeSession, followUp: TimeInterval = StrokeSequence.defaultFollowUp) {
        self.session = session
        self.followUp = followUp
    }

    public var outcome: Outcome { session.outcome }

    @discardableResult
    public mutating func feed(dx: CGFloat, dy: CGFloat) -> Direction? {
        guard strokeActive else { return nil }
        return session.feed(dx: dx, dy: dy)
    }

    /// Switches the grid mid-gesture (a grid modifier pressed after the swipe
    /// began). Returns true when that changes the outcome, so the tooltip and
    /// live preview must be redrawn even though no new step registered.
    @discardableResult
    public mutating func setGrid(_ grid: Grid) -> Bool {
        guard session.mode == .window, session.context.grid != grid else { return false }
        let before = session.outcome
        session.context.grid = grid
        return session.outcome != before
    }

    /// Where the live preview goes for the gesture so far (nil: no preview).
    public var previewLayout: Layout? { session.outcome.layout }

    /// Fingers rested mid-stroke (see `SwipeSession.rest`).
    public mutating func rest() { session.rest() }

    /// The fingers lifted at `time`.
    public mutating func lift(at time: TimeInterval) -> LiftEffect {
        strokeActive = false
        let o = session.outcome
        if session.endsOnLift, o != .none {
            deadline = nil
            if o != applied { applied = o }
            return .finish(o)
        }
        deadline = time + followUp
        if Resolver.waitsForFollowUp(o) || o == .none || o == applied { return .pending(o) }
        applied = o
        return .apply(o)
    }

    /// A stroke began at `time`. Returns true when it continues this gesture;
    /// false means this gesture should be expired first and a new one started.
    public mutating func continues(at time: TimeInterval) -> Bool {
        guard !strokeActive, let d = deadline, time <= d else { return false }
        session.beginStroke()
        strokeActive = true
        deadline = nil
        return true
    }

    /// The decision window closed: what is still to be done, if anything.
    public mutating func expire() -> Outcome? {
        deadline = nil
        let o = session.outcome
        guard o != .none, o != applied else { return nil }
        applied = o
        return o
    }
}

/// Repeats of a discrete gesture (Swish: "Pinch in once to close a window.
/// Pinch in twice to quit an application."). A first occurrence whose action
/// a repeat would replace waits until `deadline`; a repeat that *starts*
/// before then counts, however long it takes.
public struct RepeatSequence<Kind: Equatable, Action> {
    public let window: TimeInterval
    public private(set) var kind: Kind?
    public private(set) var count = 0
    public private(set) var deadline: TimeInterval?
    /// The action waiting for the window to close.
    public private(set) var pending: Action?
    private var followUpInProgress = false

    public init(window: TimeInterval = StrokeSequence.defaultFollowUp) {
        self.window = window
    }

    /// A new gesture began at `time`. Returns actions to perform now (a pending
    /// action whose window already closed).
    public mutating func begin(at time: TimeInterval) -> [Action] {
        if let d = deadline, time <= d, kind != nil {
            followUpInProgress = true
            return []
        }
        return flush()
    }

    /// The gesture ended. `kind` is nil when it was too small to count.
    /// `rule` maps (kind, count) to the action and whether it waits for a repeat.
    public mutating func end(_ kind: Kind?, at time: TimeInterval,
                             rule: (Kind, Int) -> (action: Action, waits: Bool)?) -> [Action] {
        defer { followUpInProgress = false }
        guard let kind else { return followUpInProgress ? flush() : [] }
        let repeated = followUpInProgress && self.kind == kind
        var out: [Action] = repeated ? [] : flush()
        let n = repeated ? count + 1 : 1
        pending = nil
        guard let r = rule(kind, n) else { reset(); return out }
        if r.waits {
            self.kind = kind
            count = n
            deadline = time + window
            pending = r.action
        } else {
            out.append(r.action)
            reset()
        }
        return out
    }

    /// The window closed at `time`: the pending action, unless a repeat is in progress.
    public mutating func expire(at time: TimeInterval) -> Action? {
        guard !followUpInProgress, let d = deadline, time >= d else { return nil }
        return flush().first
    }

    private mutating func flush() -> [Action] {
        let out = pending.map { [$0] } ?? []
        reset()
        return out
    }

    private mutating func reset() {
        pending = nil
        kind = nil
        count = 0
        deadline = nil
        followUpInProgress = false
    }
}

/// What pinches do (Swish's help texts).
public enum PinchRules {
    public enum Kind: Equatable, Sendable { case inward, outward }

    /// Title bar. "Pinch in once to close a window. Pinch in twice to quit an
    /// application." "Pinch out ... to enter or exit fullscreen mode." "On a
    /// two screen setup, use the screen modifier or pinch out twice to directly
    /// enter fullscreen mode on the other screen."
    public static func window(_ kind: Kind, count: Int, general: Bool, screenModifier: Bool,
                              otherScreen: Direction?, isFullScreen: Bool) -> (action: Outcome, waits: Bool) {
        switch kind {
        case .inward:
            if general || count >= 2 { return (.quitApp, false) }
            return (.close, true)
        case .outward:
            if let d = otherScreen, !isFullScreen, screenModifier || count >= 2 { return (.fullScreenOnScreen(d), false) }
            // With a second screen, wait: a second pinch goes full screen there.
            return (.toggleFullScreen, otherScreen != nil && !isFullScreen)
        }
    }

    /// Dock icon. "Pinch in to quit an application." "Alternatively, pinch in
    /// twice to minimize all windows." "Pinch out to open a new tab or window."
    /// "Alternatively, pinch out twice to unminimize all windows."
    public static func dock(_ kind: Kind, count: Int) -> (action: DockAction, waits: Bool) {
        switch (kind, count >= 2) {
        case (.inward, false): return (.quit, true)
        case (.inward, true): return (.minimize(all: true), false)
        case (.outward, false): return (.newWindow, true)
        case (.outward, true): return (.unminimize(all: true), false)
        }
    }
}

/// Swish's modifier keys, matched exactly on ⇧⌃⌥⌘. Defaults follow Swish
/// (secondary ⇧, tertiary ⇧⌥, screen ⌘) with Franklin's general modifier ⌥.
/// ⌃ also moves screens, as it did in this fork before.
public enum ModifierRole: Equatable, Sendable {
    case none, general, screen, secondary, tertiary

    public static let shift: UInt64 = 0x20000, control: UInt64 = 0x40000,
                      option: UInt64 = 0x80000, command: UInt64 = 0x100000

    public init(flags: UInt64) {
        switch flags & (Self.shift | Self.control | Self.option | Self.command) {
        case Self.shift: self = .secondary
        case Self.shift | Self.option: self = .tertiary
        case Self.option: self = .general
        case Self.command, Self.control: self = .screen
        default: self = .none
        }
    }

    /// Grid modifiers only ever upgrade a gesture: ⇧⌥ outranks ⇧, which
    /// outranks none, so letting go of ⌥ a moment before the fingers lift
    /// does not drop a ninth back to a sixth.
    public var gridRank: Int {
        switch self {
        case .tertiary: return 2
        case .secondary: return 1
        default: return 0
        }
    }

    /// The grid a title-bar swipe uses with this modifier held.
    public func grid(base: Grid) -> Grid {
        switch self {
        case .secondary: return .thirds
        case .tertiary: return .ninths
        default: return base
        }
    }
}
