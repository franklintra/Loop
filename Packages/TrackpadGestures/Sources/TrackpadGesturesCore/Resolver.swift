import CoreGraphics

/// Everything about the window and settings that affects what a gesture does.
public struct GestureContext: Sendable {
    /// Snap state of the window when the gesture began (nil = unsnapped).
    public var origin: Layout?
    public var grid: Grid
    /// Swipe up fills "almost" the whole desktop instead of all of it.
    public var upFillsAlmost: Bool
    /// Two fingers rested on the trackpad before the swipe started.
    public var hold: Bool
    public var isFullScreen: Bool
    /// Directions in which another screen exists.
    public var screens: Set<Direction>
    /// 2×2 grid: tap, hold and swipe sideways moves the window to another space.
    public var holdMovesSpace: Bool

    public init(origin: Layout? = nil, grid: Grid = .halves, upFillsAlmost: Bool = false,
                hold: Bool = false, isFullScreen: Bool = false, screens: Set<Direction> = [],
                holdMovesSpace: Bool = true) {
        self.origin = origin
        self.grid = grid
        self.upFillsAlmost = upFillsAlmost
        self.hold = hold
        self.isFullScreen = isFullScreen
        self.screens = screens
        self.holdMovesSpace = holdMovesSpace
    }
}

/// Resolves a whole title-bar gesture, i.e. every swipe made since the gesture
/// began (several strokes made in quick succession count as one gesture), into
/// what should happen. This follows Swish's own help texts:
///
/// * Every gesture starts fresh: a swipe up maximizes even if the window is a half.
/// * "Swipe horizontally to snap to the left or right half of the screen."
/// * "Swipe horizontally and vertically to snap to a quarter. Both orders work."
/// * "Swipe up once to fill the entire desktop area."
/// * "Double-swipe vertically to snap to the top or bottom half of the screen."
/// * "Swipe down once to minimize a window." A swipe down therefore waits for
///   the follow-up window before it minimizes (see `StrokeSequence`).
/// * "Pinch out or tap, hold and swipe up to enter or exit fullscreen mode."
///   "In fullscreen mode, tap and hold before swiping down."
/// * 3 × 2 (secondary modifier): "Swipe horizontally to switch between thirds and
///   two-thirds. Tap and hold to access the middle third directly. In addition,
///   swipe vertically to access the upper and lower halves of those thirds."
/// * 3 × 3 (tertiary modifier): "Swipe to access ninths, two-ninths and
///   four-ninths in a 3 × 3 grid." A second swipe along an axis spans two cells
///   on that axis, as a second sideways swipe gives two thirds in 3 × 2.
public enum Resolver {
    public static func resolve(_ steps: [Direction], _ ctx: GestureContext) -> Outcome {
        guard let last = steps.last else { return .none }

        if ctx.isFullScreen {
            // Only leaving full screen makes sense here (Swish: tap, hold, swipe down).
            return last == .down || last == .up ? .toggleFullScreen : .none
        }

        let horizontals = steps.filter(\.isHorizontal)
        let verticals = steps.filter { !$0.isHorizontal }

        // Vertical intent: the trailing run of the most recent vertical direction.
        let vDir = verticals.last
        let vCount = vDir.map { d in verticals.reversed().prefix { $0 == d }.count } ?? 0
        // Horizontal intent: last horizontal direction; both directions = middle column.
        let hDir = horizontals.last
        let hCount = hDir.map { d in horizontals.reversed().prefix { $0 == d }.count } ?? 0
        let bothSides = horizontals.contains(.left) && horizontals.contains(.right)

        switch (hDir, vDir) {
        case (nil, nil):
            return .none

        case (nil, let v?):
            return vertical(v, count: vCount, ctx)

        case (let h?, nil):
            // 2×2 grid: tap, hold and swipe sideways moves the window between
            // Mission Control spaces (thirds grids use hold for the middle third).
            if ctx.grid == .halves, ctx.hold, ctx.holdMovesSpace { return .moveSpace(h) }
            return horizontal(h, count: hCount, middle: bothSides || ctx.hold, single: steps.count == 1, ctx)

        case (let h?, let v?):
            let middleRow = verticals.contains(.up) && verticals.contains(.down)
            return corner(h, v, hCount: hCount, vCount: vCount, middleRow: middleRow,
                          middle: bothSides || ctx.hold, ctx)
        }
    }

    /// Outcomes that end the gesture at once: no follow-up stroke can change them.
    public static func endsGesture(_ outcome: Outcome) -> Bool {
        switch outcome {
        case .toggleFullScreen, .moveSpace, .quitApp, .fullScreenOnScreen,
             .minimizeAll(allScreens: true), .unminimizeAll(allScreens: true):
            return true
        default:
            return false
        }
    }

    /// Outcomes that can't be undone and that a second, identical swipe turns
    /// into something else (down once minimizes, down twice snaps the bottom
    /// half). They wait for the follow-up window to close before they happen.
    public static func waitsForFollowUp(_ outcome: Outcome) -> Bool {
        switch outcome {
        case .minimize, .close, .minimizeAll(allScreens: false), .unminimizeAll(allScreens: false):
            return true
        default:
            return false
        }
    }

    // MARK: Pieces

    private static func vertical(_ v: Direction, count: Int, _ ctx: GestureContext) -> Outcome {
        let column = ctx.origin?.thirdColumn
        if v == .up {
            if count == 1 {
                if ctx.hold { return .toggleFullScreen }
                return .layout(ctx.upFillsAlmost ? .almostMaximize : .maximize)
            }
            switch (ctx.grid, column) {
            case (.thirds, let c?): return .layout(Layout.topSixth(c))
            case (.ninths, let c?): return .layout(.ninth(col: c, row: 0))
            default: return .layout(.topHalf)
            }
        } else {
            // Hold, or a second swipe down, for the bottom half.
            guard ctx.hold || count >= 2 else { return .minimize }
            switch (ctx.grid, column) {
            case (.thirds, let c?): return .layout(Layout.bottomSixth(c))
            case (.ninths, let c?): return .layout(.ninth(col: c, row: 2))
            default: return .layout(.bottomHalf)
            }
        }
    }

    private static func horizontal(_ h: Direction, count: Int, middle: Bool, single: Bool, _ ctx: GestureContext) -> Outcome {
        let left = h == .left
        switch ctx.grid {
        case .halves:
            let half: Layout = left ? .leftHalf : .rightHalf
            // Already in that half: carry on to the next screen in that direction.
            if single, ctx.origin == half, ctx.screens.contains(h) {
                return .layoutOnScreen(left ? .rightHalf : .leftHalf, h)
            }
            return .layout(half)

        case .thirds, .ninths:
            if middle { return .layout(.centerThird) }
            let third: Layout = left ? .leftThird : .rightThird
            let twoThirds: Layout = left ? .leftTwoThirds : .rightTwoThirds
            if count >= 2 { return .layout(twoThirds) }
            // A fresh swipe toggles between the third and two thirds on that side.
            if single, ctx.origin == third { return .layout(twoThirds) }
            return .layout(third)
        }
    }

    private static func corner(_ h: Direction, _ v: Direction, hCount: Int, vCount: Int, middleRow: Bool,
                               middle: Bool, _ ctx: GestureContext) -> Outcome {
        let left = h == .left, top = v == .up
        // Columns: one third, two thirds after a second sideways swipe, or the
        // middle third (both sides, or tap and hold).
        let width = middle ? 1 : (hCount >= 2 ? 2 : 1)
        let col = middle ? 1 : (left ? 0 : 3 - width)
        switch ctx.grid {
        case .halves:
            return .layout(top ? (left ? .topLeft : .topRight) : (left ? .bottomLeft : .bottomRight))
        case .thirds:
            return .layout(Layout.block(col: col, row: top ? 0 : 1, width: width, height: 1, columns: 3, rows: 2))
        case .ninths:
            // Rows: the top or bottom row, two rows after a second vertical
            // swipe, or the middle row (up and down in the same gesture).
            let height = middleRow ? 1 : (vCount >= 2 ? 2 : 1)
            let row = middleRow ? 1 : (top ? 0 : 3 - height)
            return .layout(Layout.block(col: col, row: row, width: width, height: height, columns: 3, rows: 3))
        }
    }
}

/// What a swipe on a Dock icon does (Swish's Dock gestures).
public enum DockAction: Equatable, Sendable {
    case none
    /// Restore the last minimized window (all with the secondary modifier) and chain it.
    case unminimize(all: Bool)
    /// Minimize the frontmost window (all with the secondary modifier).
    case minimize(all: Bool)
    /// Activate the next / previous window of the app and chain it.
    case cycle(forward: Bool)
    case quit
    case newWindow
    case hide(others: Bool)

    public static func swipe(_ d: Direction, secondary: Bool) -> DockAction {
        switch d {
        case .up: return .unminimize(all: secondary)
        case .down: return .minimize(all: secondary)
        case .right: return .cycle(forward: true)
        case .left: return .cycle(forward: false)
        }
    }

    public var title: String {
        switch self {
        case .none: return ""
        case .unminimize(let all): return all ? "Restore All Windows" : "Restore Window"
        case .minimize(let all): return all ? "Minimize All Windows" : "Minimize Window"
        case .cycle(let forward): return forward ? "Next Window" : "Previous Window"
        case .quit: return "Quit App"
        case .newWindow: return "New Window"
        case .hide(let others): return others ? "Hide Other Apps" : "Hide App"
        }
    }
}
