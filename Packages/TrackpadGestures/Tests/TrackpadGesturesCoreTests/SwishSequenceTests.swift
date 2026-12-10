import CoreGraphics
import Foundation
import Testing
@testable import TrackpadGesturesCore

/// Synthetic event sequences for the gesture state machine: strokes are fed
/// as scroll deltas (+dy = fingers down), lifts and new strokes carry times.
private func swipe(_ seq: inout StrokeSequence, _ dir: Direction, distance: CGFloat = 60) {
    // Several small deltas, as a real trackpad sends them.
    let n = 6
    for _ in 0..<n {
        let d = distance / CGFloat(n)
        switch dir {
        case .left: seq.feed(dx: -d, dy: 0)
        case .right: seq.feed(dx: d, dy: 0)
        case .up: seq.feed(dx: 0, dy: -d)
        case .down: seq.feed(dx: 0, dy: d)
        }
    }
}

private func window(grid: Grid = .halves, origin: Layout? = nil, hold: Bool = false) -> StrokeSequence {
    StrokeSequence(session: SwipeSession(mode: .window, context: GestureContext(origin: origin, grid: grid, hold: hold),
                                         threshold: 40))
}

@Suite("Double swipe (decision window)")
struct DoubleSwipeTests {
    @Test("Down once, no second swipe: minimize only after the window closes")
    func downOnceMinimizesAfterWindow() {
        var s = window()
        swipe(&s, .down)
        do { let r = s.lift(at: 10.0); #expect(r == .pending(.minimize)) }
        #expect(s.deadline == 10.3)
        // No new stroke arrives.
        do { let r = s.expire(); #expect(r == .minimize) }
    }

    @Test("Down, lift, down again within 300 ms: bottom half, never minimize")
    func downTwiceAcrossLifts() {
        var s = window()
        swipe(&s, .down)
        do { let r = s.lift(at: 10.0); #expect(r == .pending(.minimize)) }
        do { let r = s.continues(at: 10.25); #expect(r) }
        swipe(&s, .down)
        do { let r = s.lift(at: 10.5); #expect(r == .apply(.layout(.bottomHalf))) }
        do { let r = s.expire(); #expect(r == nil) }
    }

    @Test("Down, then a second stroke too late: the first gesture minimizes on its own")
    func secondStrokeTooLate() {
        var s = window()
        swipe(&s, .down)
        _ = s.lift(at: 10.0)
        do { let r = s.continues(at: 10.31); #expect(!r) }
        do { let r = s.expire(); #expect(r == .minimize) }
    }

    @Test("Down, pause without lifting, down: bottom half (Swish's rest-to-repeat)")
    func downTwiceWithRest() {
        var s = window()
        swipe(&s, .down)
        swipe(&s, .down, distance: 200)   // a long swipe still counts once
        #expect(s.session.steps == [.down])
        s.rest()
        swipe(&s, .down)
        #expect(s.session.steps == [.down, .down])
        do { let r = s.lift(at: 1); #expect(r == .apply(.layout(.bottomHalf))) }
    }

    @Test("Down then sideways in a second stroke: a bottom quarter (both orders work)")
    func downThenSideways() {
        var s = window()
        swipe(&s, .down)
        _ = s.lift(at: 0)
        do { let r = s.continues(at: 0.1); #expect(r) }
        swipe(&s, .left)
        do { let r = s.lift(at: 0.3); #expect(r == .apply(.layout(.bottomLeft))) }
    }

    @Test("Up applies at once; up again turns the window into the top half")
    func upTwice() {
        var s = window()
        swipe(&s, .up)
        do { let r = s.lift(at: 0); #expect(r == .apply(.layout(.maximize))) }
        do { let r = s.continues(at: 0.2); #expect(r) }
        swipe(&s, .up)
        do { let r = s.lift(at: 0.4); #expect(r == .apply(.layout(.topHalf))) }
        do { let r = s.expire(); #expect(r == nil) }
    }

    @Test("Tap, hold and swipe up: full screen, gesture ends at once")
    func holdUpEnds() {
        var s = window(hold: true)
        swipe(&s, .up)
        do { let r = s.lift(at: 0); #expect(r == .finish(.toggleFullScreen)) }
        #expect(s.deadline == nil)
    }

    @Test("A stroke too short for a step leaves nothing to do")
    func tinyStroke() {
        var s = window()
        s.feed(dx: 5, dy: 5)
        do { let r = s.lift(at: 0); #expect(r == .pending(.none)) }
        do { let r = s.expire(); #expect(r == nil) }
    }

    @Test("Sideways twice in 3 × 2: two thirds")
    func sidewaysTwiceThirds() {
        var s = window(grid: .thirds)
        swipe(&s, .left)
        do { let r = s.lift(at: 0); #expect(r == .apply(.layout(.leftThird))) }
        do { let r = s.continues(at: 0.2); #expect(r) }
        swipe(&s, .left)
        do { let r = s.lift(at: 0.4); #expect(r == .apply(.layout(.leftTwoThirds))) }
    }

    @Test("General modifier: down once closes after the window, down twice quits at once")
    func generalDownTwiceQuits() {
        var once = StrokeSequence(session: SwipeSession(mode: .generalModifier, threshold: 40))
        swipe(&once, .down)
        do { let r = once.lift(at: 0); #expect(r == .pending(.close)) }
        do { let r = once.expire(); #expect(r == .close) }

        var twice = StrokeSequence(session: SwipeSession(mode: .generalModifier, threshold: 40))
        swipe(&twice, .down)
        _ = twice.lift(at: 0)
        do { let r = twice.continues(at: 0.2); #expect(r) }
        swipe(&twice, .down)
        do { let r = twice.lift(at: 0.4); #expect(r == .finish(.quitApp)) }
    }

    @Test("Menu bar: down once minimizes this screen after the window, twice all screens")
    func menubarTwice() {
        var once = StrokeSequence(session: SwipeSession(mode: .menubar(secondary: false), threshold: 40))
        swipe(&once, .down)
        do { let r = once.lift(at: 0); #expect(r == .pending(.minimizeAll(allScreens: false))) }
        do { let r = once.expire(); #expect(r == .minimizeAll(allScreens: false)) }

        var twice = StrokeSequence(session: SwipeSession(mode: .menubar(secondary: false), threshold: 40))
        swipe(&twice, .up)
        _ = twice.lift(at: 0)
        do { let r = twice.continues(at: 0.1); #expect(r) }
        swipe(&twice, .up)
        do { let r = twice.lift(at: 0.3); #expect(r == .finish(.unminimizeAll(allScreens: true))) }

        var shift = StrokeSequence(session: SwipeSession(mode: .menubar(secondary: true), threshold: 40))
        swipe(&shift, .down)
        do { let r = shift.lift(at: 0); #expect(r == .finish(.minimizeAll(allScreens: true))) }
    }
}

@Suite("Ninths, thirds and sixths by modifier")
struct GridByModifierTests {
    private func run(_ strokes: [[Direction]], grid: Grid, origin: Layout? = nil, hold: Bool = false) -> Outcome {
        var s = window(grid: grid, origin: origin, hold: hold)
        var t: TimeInterval = 0
        for (i, stroke) in strokes.enumerated() {
            if i > 0 { let c = s.continues(at: t + 0.1); #expect(c); t += 0.1 }
            for (j, d) in stroke.enumerated() {
                if j > 0, stroke[j - 1] == d { s.rest() }
                swipe(&s, d)
            }
            _ = s.lift(at: t)
        }
        return s.outcome
    }

    @Test("Modifiers pick the grid: none 2 × 2, ⇧ 3 × 2, ⇧⌥ 3 × 3, ⌥ general, ⌘/⌃ screen")
    func modifierRoles() {
        #expect(ModifierRole(flags: 0) == .none)
        #expect(ModifierRole(flags: ModifierRole.shift) == .secondary)
        #expect(ModifierRole(flags: ModifierRole.shift | ModifierRole.option) == .tertiary)
        #expect(ModifierRole(flags: ModifierRole.option) == .general)
        #expect(ModifierRole(flags: ModifierRole.command) == .screen)
        #expect(ModifierRole(flags: ModifierRole.control) == .screen)
        #expect(ModifierRole(flags: ModifierRole.command | ModifierRole.shift) == .none)
        // Caps Lock / fn bits are ignored.
        #expect(ModifierRole(flags: ModifierRole.shift | 0x10000 | 0x800000) == .secondary)
        #expect(ModifierRole.none.grid(base: .halves) == .halves)
        #expect(ModifierRole.secondary.grid(base: .halves) == .thirds)
        #expect(ModifierRole.tertiary.grid(base: .halves) == .ninths)
    }

    @Test("Same gesture, three grids: quarter, sixth, ninth")
    func sameGestureThreeGrids() {
        #expect(run([[.left, .up]], grid: .halves) == .layout(.topLeft))
        #expect(run([[.left, .up]], grid: .thirds) == .layout(.topLeftSixth))
        #expect(run([[.left, .up]], grid: .ninths) == .layout(.ninth(col: 0, row: 0)))
    }

    @Test("3 × 3: every ninth, with the middle column by hold and the middle row by up and down")
    func everyNinth() {
        #expect(run([[.right, .down]], grid: .ninths) == .layout(.ninth(col: 2, row: 2)))
        #expect(run([[.left, .up, .down]], grid: .ninths) == .layout(.ninth(col: 0, row: 1)))
        #expect(run([[.right, .up]], grid: .ninths, hold: true) == .layout(.ninth(col: 1, row: 0)))
        #expect(run([[.left, .right, .down]], grid: .ninths) == .layout(.ninth(col: 1, row: 2)))
    }

    @Test("3 × 3: a second swipe on an axis spans two cells (two- and four-ninths)")
    func twoAndFourNinths() {
        #expect(run([[.left, .up], [.up]], grid: .ninths)
                == .layout(.cells(col: 0, row: 0, width: 1, height: 2, columns: 3, rows: 3)))
        #expect(run([[.right], [.right, .down]], grid: .ninths)
                == .layout(.cells(col: 1, row: 2, width: 2, height: 1, columns: 3, rows: 3)))
        #expect(run([[.left, .left, .up, .up]], grid: .ninths)
                == .layout(.cells(col: 0, row: 0, width: 2, height: 2, columns: 3, rows: 3)))
        #expect(run([[.right], [.down], [.right], [.down]], grid: .ninths)
                == .layout(.cells(col: 1, row: 1, width: 2, height: 2, columns: 3, rows: 3)))
    }

    @Test("3 × 2: sideways twice then vertical: half of the two thirds")
    func twoThirdsHalves() {
        #expect(run([[.left], [.left, .down]], grid: .thirds)
                == .layout(.cells(col: 0, row: 1, width: 2, height: 1, columns: 3, rows: 2)))
        #expect(run([[.right, .up]], grid: .thirds, hold: true) == .layout(.topCenterSixth))
    }

    @Test("3 × 3 on a third column: up twice and down twice give its top and bottom ninth")
    func verticalOnColumn() {
        #expect(run([[.up], [.up]], grid: .ninths, origin: .rightThird) == .layout(.ninth(col: 2, row: 0)))
        #expect(run([[.down], [.down]], grid: .ninths, origin: .leftThird) == .layout(.ninth(col: 0, row: 2)))
        #expect(run([[.down], [.down]], grid: .halves) == .layout(.bottomHalf))
    }

    @Test("Blocks normalise to named layouts and round-trip through detection")
    func blocks() {
        #expect(Layout.block(col: 0, row: 0, width: 1, height: 1, columns: 3, rows: 3) == .ninth(col: 0, row: 0))
        #expect(Layout.block(col: 1, row: 0, width: 1, height: 1, columns: 3, rows: 2) == .topCenterSixth)
        #expect(Layout.block(col: 0, row: 0, width: 2, height: 3, columns: 3, rows: 3) == .leftTwoThirds)
        #expect(Layout.block(col: 2, row: 0, width: 1, height: 3, columns: 3, rows: 3) == .rightThird)
        let area = CGRect(x: 0, y: 25, width: 1512, height: 920)
        for l in Layout.multiCellBlocks {
            #expect(Geometry.detect(frame: l.rect(in: area, gap: 8), area: area, gap: 8) == l, "\(l)")
            #expect(!l.title.isEmpty)
        }
    }
}

@Suite("Pinch repeats")
struct PinchRepeatTests {
    private typealias Seq = RepeatSequence<PinchRules.Kind, Outcome>
    private func rule(otherScreen: Direction? = nil) -> (PinchRules.Kind, Int) -> (action: Outcome, waits: Bool)? {
        { k, n in PinchRules.window(k, count: n, general: false, screenModifier: false,
                                    otherScreen: otherScreen, isFullScreen: false) }
    }

    @Test("Pinch in once: close, after the window")
    func pinchOnceCloses() {
        var s = Seq()
        do { let r = s.begin(at: 0); #expect(r.isEmpty) }
        do { let r = s.end(.inward, at: 0.4, rule: rule()); #expect(r.isEmpty) }
        do { let r = s.expire(at: 0.6); #expect(r == nil) }
        do { let r = s.expire(at: 0.7); #expect(r == .close) }
    }

    @Test("Pinch in twice: quit, never close")
    func pinchTwiceQuits() {
        var s = Seq()
        _ = s.begin(at: 0)
        _ = s.end(.inward, at: 0.4, rule: rule())
        // The second pinch starts inside the window and ends after it.
        do { let r = s.begin(at: 0.6); #expect(r.isEmpty) }
        do { let r = s.expire(at: 0.75); #expect(r == nil) }
        do { let r = s.end(.inward, at: 1.0, rule: rule()); #expect(r == [.quitApp]) }
        #expect(s.pending == nil)
    }

    @Test("Pinch in, then a pinch out: close first, then full screen")
    func differentKinds() {
        var s = Seq()
        _ = s.begin(at: 0)
        _ = s.end(.inward, at: 0.3, rule: rule())
        _ = s.begin(at: 0.5)
        do { let r = s.end(.outward, at: 0.8, rule: rule()); #expect(r == [.close, .toggleFullScreen]) }
    }

    @Test("A late second pinch flushes the first")
    func latePinch() {
        var s = Seq()
        _ = s.begin(at: 0)
        _ = s.end(.inward, at: 0.3, rule: rule())
        do { let r = s.begin(at: 0.7); #expect(r == [.close]) }
    }

    @Test("Two screens: pinch out once waits, twice goes full screen on the other screen")
    func pinchOutTwice() {
        var s = Seq()
        _ = s.begin(at: 0)
        do { let r = s.end(.outward, at: 0.3, rule: rule(otherScreen: .right)); #expect(r.isEmpty) }
        _ = s.begin(at: 0.5)
        do { let r = s.end(.outward, at: 0.8, rule: rule(otherScreen: .right)); #expect(r == [.fullScreenOnScreen(.right)]) }
        var one = Seq()
        _ = one.begin(at: 0)
        do { let r = one.end(.outward, at: 0.3, rule: rule()); #expect(r == [.toggleFullScreen]) }
    }

    @Test("Dock: pinch in twice minimizes all, pinch out twice restores all")
    func dockPinches() {
        #expect(PinchRules.dock(.inward, count: 1) == (.quit, true))
        #expect(PinchRules.dock(.inward, count: 2).action == .minimize(all: true))
        #expect(PinchRules.dock(.outward, count: 1).action == .newWindow)
        #expect(PinchRules.dock(.outward, count: 2).action == .unminimize(all: true))
    }
}
