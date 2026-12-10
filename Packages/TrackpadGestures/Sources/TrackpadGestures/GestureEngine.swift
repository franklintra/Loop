import AppKit
import os
import ApplicationServices
import TrackpadGesturesCore

/// Intercepts trackpad scroll / pinch / smart-zoom events through a CGEventTap.
/// Gestures that start over a window's title bar, a Dock icon or the menu bar
/// are swallowed (the app underneath never sees them) and turned into actions.
/// The tap's mask holds only scroll, magnify and smart-magnify events: key
/// events never pass through it.
private let dragLog = Logger(subsystem: "com.franklintra.loop.trackpad", category: "drag")
private func logDrag(_ message: String) { dragLog.log("\(message, privacy: .public)") }

final class GestureEngine {
    private let wm: WindowManager
    /// Created on first use, so an idle engine owns no extra windows.
    /// Swish's live tooltip (full-size preview) and its pointer tooltip.
    lazy var overlay = LivePreview()
    lazy var hud = SwishTooltip()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    // Raw CGEventType values; the gesture ones are not in the Swift enum.
    private enum EventType {
        static let scrollWheel: UInt32 = 22
        static let magnify: UInt32 = 30
        static let smartMagnify: UInt32 = 32
        static let tapDisabledByTimeout: UInt32 = 0xFFFF_FFFE
        static let tapDisabledByUserInput: UInt32 = 0xFFFF_FFFF
    }

    // CGScrollPhase / CGMomentumScrollPhase values.
    private enum Phase {
        static let began: Int64 = 1, changed: Int64 = 2, ended: Int64 = 4, cancelled: Int64 = 8, mayBegin: Int64 = 128
        static let momentumEnd: Int64 = 3
    }

    private enum Target {
        case window(AXUIElement)
        case menubar(NSScreen)
        case dock(NSRunningApplication)

        var window: AXUIElement? { if case .window(let w) = self { return w } else { return nil } }
    }

    private struct Gesture {
        let target: Target
        var seq: StrokeSequence
        let anchor: CGPoint
        /// Resting too long cancelled it; its scrolls are swallowed until the lift.
        var cancelled = false
        /// Strongest grid modifier seen so far (⇧ 3 × 2, ⇧⌥ 3 × 3).
        var gridRole: ModifierRole = .none
        /// Title-bar context, kept so a gesture begun with ⌥ alone can become a
        /// ⇧⌥ snapping gesture when ⇧ lands a moment later.
        var windowContext: GestureContext?
        var session: SwipeSession { seq.session }
        var strokeActive: Bool { seq.strokeActive }
    }

    /// Swish's decision window: a new stroke that starts this soon after the
    /// lift continues the gesture (down twice = bottom half, not minimize).
    private let followUpWindow: TimeInterval = StrokeSequence.defaultFollowUp
    /// Fingers resting this long before moving count as "tap and hold".
    private let holdDuration: TimeInterval = 0.3
    /// Fingers resting this long mid-swipe: the next movement may repeat the
    /// same direction (Swish: pause until you feel the haptic feedback).
    private let restDuration: TimeInterval = 0.2
    /// Fingers resting this long mid-swipe cancel the gesture (Swish default 0.8 s).
    private let cancelDuration: TimeInterval = 0.8

    private var gesture: Gesture?
    private var finalizeWork: DispatchWorkItem?
    private var restWork: DispatchWorkItem?
    private var mayBegin: (time: TimeInterval, point: CGPoint)?
    private var pinch: (target: Target, total: CGFloat, shown: TooltipContent?, flags: CGEventFlags)?
    /// Pinch repeats per target (pinch in twice = quit).
    private struct PinchKey: Equatable { let kind: PinchRules.Kind; let target: String }
    private var pinchRepeats = RepeatSequence<PinchKey, () -> Void>()
    private var pinchWork: DispatchWorkItem?
    private var swallowMomentum = false
    /// The window most recently acted on keeps receiving gestures (even away
    /// from its title bar) for a moment while the pointer stays put.
    private var chained: (window: AXUIElement, anchor: CGPoint, until: TimeInterval)?

    init(windowManager: WindowManager) { wm = windowManager }

    var isRunning: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }
    /// An event tap exists (enabled or not). Revoking permission must remove it.
    var hasTap: Bool { tap != nil }
    /// Called on the main thread when the tap is torn down because
    /// Accessibility access disappeared.
    var onPermissionLost: (() -> Void)?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    @discardableResult
    func start() -> Bool {
        if tap != nil { return true }
        let mask = (CGEventMask(1) << CGEventMask(EventType.scrollWheel)) | (CGEventMask(1) << CGEventMask(EventType.magnify))
            | (CGEventMask(1) << CGEventMask(EventType.smartMagnify))
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let engine = Unmanaged<GestureEngine>.fromOpaque(refcon!).takeUnretainedValue()
            return engine.handle(rawType: unsafeBitCast(type, to: UInt32.self), event: event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            NSLog("TrackpadGestures: could not create event tap (Accessibility permission missing?)")
            return false
        }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        startMouseTap()
        NSLog("TrackpadGestures: event tap running")
        return true
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
        if let mouseTap { CGEvent.tapEnable(tap: mouseTap, enable: false); CFMachPortInvalidate(mouseTap) }
        if let mouseSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), mouseSource, .commonModes) }
        mouseTap = nil; mouseSource = nil; drag = nil
        reset()
    }

    // MARK: Drag to unsnap

    /// Counters for `--drag-test`.
    var dragStats = (mouseDowns: 0, candidates: 0, moveChecks: 0, unsnaps: 0)

    private var mouseTap: CFMachPort?
    private var mouseSource: CFRunLoopSource?
    /// A snapped window grabbed by its title bar, waiting to see if it moves.
    private var drag: (window: AXUIElement, number: CGWindowID?, start: CGPoint, origin: CGPoint, size: CGSize,
                       ratio: CGFloat, offsetY: CGFloat, saved: CGRect, onControl: Bool)?
    /// A window just unsnapped mid-drag, to re-centre under the cursor on drop.
    private var settle: (window: AXUIElement, ratio: CGFloat, offsetY: CGFloat)?

    /// A listen-only tap for mouse down / drag / up. Listen-only taps get a copy
    /// of each event and never hold it, so clicks are never delayed.
    private func startMouseTap() {
        guard mouseTap == nil else { return }
        let mask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let engine = Unmanaged<GestureEngine>.fromOpaque(refcon!).takeUnretainedValue()
            engine.handleMouse(rawType: unsafeBitCast(type, to: UInt32.self), event: event)
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                        eventsOfInterest: mask, callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            logDrag("could not create mouse tap")
            return
        }
        logDrag("mouse tap running")
        mouseTap = t
        mouseSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), mouseSource, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    private func handleMouse(rawType: UInt32, event: CGEvent) {
        switch rawType {
        case CGEventType.leftMouseDown.rawValue:
            drag = nil
            settle = nil
            dragStats.mouseDowns += 1
            // ⇧ held: drag without unsnapping (Swish's secondary modifier).
            guard Prefs.enabled, Prefs.dragToUnsnap, !event.flags.contains(.maskShift) else { return }
            guard let c = wm.dragUnsnapCandidate(at: event.location) else { return }
            logDrag("candidate window, saved \(c.saved)")
            dragStats.candidates += 1
            let ratio = c.frame.width > 0 ? (event.location.x - c.frame.minX) / c.frame.width : 0.5
            let number = c.window.pid.flatMap { wm.windowNumber(pid: $0, frame: c.frame) }
            drag = (c.window, number, event.location, c.frame.origin, c.frame.size, ratio,
                    event.location.y - c.frame.minY, c.saved, c.onControl)
        case CGEventType.leftMouseDragged.rawValue:
            guard let d = drag else { return }
            let p = event.location
            let moved = hypot(p.x - d.start.x, p.y - d.start.y)
            guard moved >= 3 else { return }
            dragStats.moveChecks += 1
            // Only once the window itself is moving (not a click-drag on a toolbar control).
            // Where the window really is: the window server knows during a drag;
            // the Accessibility frame only updates when the drag ends.
            let live = d.number.flatMap { wm.serverBounds($0) } ?? d.window.frame
            let windowMoved = live.map { hypot($0.minX - d.origin.x, $0.minY - d.origin.y) >= 1 } ?? false
            // macOS waits a moment before it starts moving a window that fills the
            // screen, so don't wait for it: a 10 pt drag that started on the
            // title bar itself (not on a button or field) is a window drag.
            // Below the title bar (toolbars, tab strips, app content) only a
            // window the app is really moving counts: dragging there in apps
            // like Figma selects or pans, and must never move the window.
            let titleBarDrag = !d.onControl && moved >= 10 && d.offsetY <= Prefs.titlebarHeight
            guard windowMoved || titleBarDrag else { return }
            drag = nil
            // macOS's own tiling may already have restored the window's size.
            if let f = live, abs(f.width - d.size.width) >= 4 || abs(f.height - d.size.height) >= 4 {
                logDrag("window already resized by the system; leaving it")
                return
            }
            dragStats.unsnaps += 1
            logDrag("unsnapping (window moved: \(windowMoved), title bar drag: \(titleBarDrag))")
            wm.unsnapForDrag(d.window, saved: d.saved, cursor: p, grabRatio: d.ratio)
            settle = (d.window, d.ratio, min(d.offsetY, 40))
        case CGEventType.leftMouseUp.rawValue:
            if let d = drag {
                drag = nil
                // The window ended up somewhere else although we never saw it move
                // (e.g. a quick flick that started on a control): unsnap now.
                if let f = d.window.frame, hypot(f.minX - d.origin.x, f.minY - d.origin.y) >= 4,
                   abs(f.width - d.size.width) < 4, abs(f.height - d.size.height) < 4 {
                    logDrag("unsnapping at drop")
                    wm.unsnapForDrag(d.window, saved: d.saved, cursor: event.location, grabRatio: d.ratio)
                    settle = (d.window, d.ratio, min(d.offsetY, 40))
                }
            }
            if let st = settle {
                settle = nil
                let cursor = event.location
                // Let the window server finish the drop first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.wm.settleAfterDrag(st.window, cursor: cursor, grabRatio: st.ratio, grabOffsetY: st.offsetY)
                }
            }
        case 0xFFFF_FFFE, 0xFFFF_FFFF:
            // Disabled by the system: only resume if access is still granted.
            if AXIsProcessTrusted(), let mouseTap { CGEvent.tapEnable(tap: mouseTap, enable: true) }
        default:
            break
        }
    }

    private func reset() {
        finalizeWork?.cancel()
        restWork?.cancel()
        pinchWork?.cancel()
        pinchRepeats = RepeatSequence()
        gesture = nil; pinch = nil; chained = nil
        overlay.hide(); hud.hide()
    }

    // MARK: Dispatch

    private func handle(rawType: UInt32, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        switch rawType {
        case EventType.tapDisabledByTimeout, EventType.tapDisabledByUserInput:
            // Whatever was in flight is lost; don't leave stale UI behind.
            if gesture?.strokeActive == true { restWork?.cancel(); gesture = nil; overlay.hide(); hud.hide() }
            pinch = nil
            if AXIsProcessTrusted() {
                if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            } else {
                // Accessibility was revoked. Re-enabling the tap now would make
                // the system hold every click and scroll for an app that may no
                // longer receive them, freezing input. Tear it down instead.
                DispatchQueue.main.async { [weak self] in
                    self?.stop()
                    self?.onPermissionLost?()
                }
            }
            return pass
        default: break
        }
        guard Prefs.enabled else { return pass }

        let consumed: Bool
        switch rawType {
        case EventType.scrollWheel: consumed = handleScroll(event)
        case EventType.magnify: consumed = Prefs.pinchGestures && handleMagnify(event)
        case EventType.smartMagnify: consumed = Prefs.doubleTapGesture && handleSmartMagnify(event)
        default: consumed = false
        }
        return consumed ? nil : pass
    }

    /// What a gesture starting at `point` acts on.
    private func target(at point: CGPoint, hold: Bool) -> Target? {
        if let c = chained, TitlebarPolicy.chainApplies(pointer: point, anchor: c.anchor, now: now, until: c.until),
           wm.isAlive(c.window) {
            return .window(c.window)
        }
        chained = nil
        // The menu bar strip is pure geometry: no Accessibility requests needed.
        if let screen = Screens.menuBarScreen(at: point) {
            return Prefs.menubarGestures ? .menubar(screen) : nil
        }
        switch wm.hit(at: point, allowFullScreen: hold, dock: Prefs.dockGestures) {
        case .window(let w)?: return .window(w)
        case .dock(let app)?: return .dock(app)
        case nil: return nil
        }
    }

    /// Benchmark hook: what a gesture starting at `point` would target.
    func debugTargetKind(at point: CGPoint) -> String {
        switch target(at: point, hold: false) {
        case .window?: return "window"
        case .dock?: return "dock"
        case .menubar?: return "menubar"
        case nil: return "none"
        }
    }

    private func chain(_ win: AXUIElement, at point: CGPoint) {
        let t = Prefs.chainTimeout
        chained = t > 0 ? (win, point, now + t) : nil
    }

    // MARK: Swipes (two-finger scroll)

    private func handleScroll(_ event: CGEvent) -> Bool {
        guard event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1 else { return false }
        let phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)

        if momentum != 0 {
            let swallow = swallowMomentum
            if momentum == Phase.momentumEnd { swallowMomentum = false }
            return swallow
        }

        switch phase {
        case Phase.mayBegin:
            // Fingers resting without moving: the start of a possible tap-and-hold.
            mayBegin = (now, event.location)
            return gesture != nil
        case Phase.began:
            swallowMomentum = false
            defer { mayBegin = nil }
            return begin(event)
        case Phase.changed:
            guard let g = gesture, g.strokeActive else { return false }
            if !g.cancelled { accumulate(event) }
            return true
        case Phase.ended, Phase.cancelled:
            guard let g = gesture, g.strokeActive else { return false }
            restWork?.cancel()
            swallowMomentum = true
            if phase == Phase.ended, !g.cancelled { strokeEnded(at: event.location) } else { cancelGesture() }
            return true
        default:
            return gesture?.strokeActive == true
        }
    }

    private func begin(_ event: CGEvent) -> Bool {
        let point = event.location
        // A follow-up stroke of the gesture that just ended (inside the decision window).
        if var g = gesture {
            if g.strokeActive { return true }
            if hypot(point.x - g.anchor.x, point.y - g.anchor.y) <= 40, g.seq.continues(at: now) {
                finalizeWork?.cancel()
                gesture = g
                armRest()
                return true
            }
            finalize()
        }
        guard pinch == nil else { return false }

        let hold = mayBegin.map { now - $0.time >= holdDuration && hypot($0.point.x - point.x, $0.point.y - point.y) < 30 } ?? false
        guard let target = target(at: point, hold: hold) else { return false }

        let role = ModifierRole(flags: event.flags.rawValue)
        let threshold = Prefs.sensitivity
        let session: SwipeSession
        var windowContext: GestureContext?
        switch target {
        case .window(let win):
            let fullScreen = wm.isFullScreen(win)
            if role == .screen {
                session = SwipeSession(mode: .screenMove, threshold: threshold)
            } else {
                // No modifier: 2 × 2. Secondary (⇧): 3 × 2. Tertiary (⇧⌥): 3 × 3.
                let ctx = GestureContext(origin: wm.state(of: win), grid: role.grid(base: Prefs.grid),
                                         upFillsAlmost: Prefs.upFillsAlmost, hold: hold,
                                         isFullScreen: fullScreen, screens: wm.screenDirections(for: win),
                                         holdMovesSpace: Prefs.spaceGestures)
                windowContext = ctx
                if role == .general, !fullScreen {
                    // General modifier (⌥): spaces, full screen, close, quit.
                    session = SwipeSession(mode: .generalModifier, context: GestureContext(hold: hold), threshold: threshold)
                } else {
                    session = SwipeSession(mode: .window, context: ctx, threshold: threshold)
                }
            }
        case .dock:
            session = SwipeSession(mode: .dock(secondary: event.flags.contains(.maskShift)), threshold: threshold)
        case .menubar:
            session = SwipeSession(mode: .menubar(secondary: role == .secondary), threshold: threshold)
        }
        gesture = Gesture(target: target, seq: StrokeSequence(session: session, followUp: followUpWindow), anchor: point,
                          gridRole: role.gridRank > 0 ? role : .none, windowContext: windowContext)
        armRest()
        if hold { haptic() }
        return true
    }

    private func accumulate(_ event: CGEvent) {
        guard var g = gesture, let ns = NSEvent(cgEvent: event) else { return }
        // ⇧ and ⇧⌥ rarely land on the exact same event as the start of the
        // swipe. Every scroll event carries the modifier flags, so the grid is
        // re-read on each one and only ever upgraded; when that changes the
        // outcome, the tooltip and live preview are redrawn at once, so they
        // never show the 2 × 2 (or 3 × 2) target while the lift snaps a ninth.
        let role = ModifierRole(flags: event.flags.rawValue)
        var regridded = false
        if role.gridRank > g.gridRole.gridRank {
            g.gridRole = role
            let grid = role.grid(base: Prefs.grid)
            if g.session.mode == .generalModifier, g.session.steps.isEmpty, var ctx = g.windowContext {
                // Begun with ⌥ alone, but it is ⇧⌥: a snapping gesture after all.
                ctx.grid = grid
                g.seq = StrokeSequence(session: SwipeSession(mode: .window, context: ctx, threshold: g.session.threshold),
                                       followUp: followUpWindow)
            } else {
                regridded = g.seq.setGrid(grid)
            }
        }
        // Normalise so +x = fingers right, +y = fingers down, whatever the
        // natural-scrolling setting.
        let sign: CGFloat = ns.isDirectionInvertedFromDevice ? 1 : -1
        let dx = ns.scrollingDeltaX * sign, dy = ns.scrollingDeltaY * sign
        let step = g.seq.feed(dx: dx, dy: dy)
        gesture = g
        if dx != 0 || dy != 0 { armRest() }
        if step != nil { haptic() }
        if step != nil || regridded { showFeedback(for: g, at: event.location) }
    }

    /// While the fingers are down: after a short rest the next movement may
    /// repeat the same direction (with a haptic tick, as in Swish); after a
    /// long rest the gesture is cancelled.
    private func armRest() {
        restWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rested() }
        restWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + restDuration, execute: work)
    }

    private func rested() {
        guard var g = gesture, g.strokeActive, !g.cancelled, !g.session.steps.isEmpty else { return }
        g.seq.rest()
        gesture = g
        haptic()
        let work = DispatchWorkItem { [weak self] in self?.restedTooLong() }
        restWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + cancelDuration - restDuration, execute: work)
    }

    private func restedTooLong() {
        guard var g = gesture, g.strokeActive, !g.cancelled else { return }
        g.cancelled = true
        gesture = g
        overlay.hide()
        hud.hide()
    }

    /// Live preview + tooltip for the gesture so far.
    private func showFeedback(for g: Gesture, at point: CGPoint) {
        switch g.target {
        case .window(let win):
            let outcome = g.session.outcome
            if let c = TooltipContent(outcome, grid: g.session.context.grid, isFullScreen: wm.isFullScreen(win)) {
                hud.show(c, at: point)
            } else {
                hud.hide()
            }
            if outcome != .minimize, let frame = wm.previewFrame(outcome, for: win) {
                overlay.show(frame, from: win.frame)
            } else {
                overlay.hide()
            }
        case .menubar:
            if let c = TooltipContent(g.session.outcome) { hud.show(c, at: point) } else { hud.hide() }
        case .dock:
            if let c = TooltipContent(g.session.dockAction) { hud.show(c, at: point) } else { hud.hide() }
        }
    }

    private func strokeEnded(at point: CGPoint) {
        guard var g = gesture else { return }
        if case .dock(let app) = g.target {
            _ = g.seq.lift(at: now)
            gesture = g
            if let win = wm.perform(g.session.dockAction, on: app) { chain(win, at: point) }
            finalize()
            return
        }
        let effect = g.seq.lift(at: now)
        gesture = g
        overlay.hide()
        switch effect {
        case .finish(let o):
            perform(o, on: g.target)
            finalize()
        case .apply(let o):
            hud.hide()
            perform(o, on: g.target)
            scheduleFinalize()
        case .pending(let o):
            // Minimize, close: nothing happens until the decision window closes;
            // the tooltip stays up until then.
            if o == .none { hud.hide() }
            scheduleFinalize()
        }
    }

    private func perform(_ outcome: Outcome, on target: Target) {
        switch target {
        case .window(let win):
            if case .moveSpace = outcome, !Prefs.spaceGestures { return }
            wm.apply(outcome, to: win)
        case .menubar(let screen):
            switch outcome {
            case .minimizeAll(let all): wm.minimizeAll(on: all ? nil : screen)
            case .unminimizeAll(let all): wm.unminimizeAll(on: all ? nil : screen)
            default: break
            }
        case .dock:
            break
        }
    }

    private func scheduleFinalize() {
        finalizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finalize() }
        finalizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + followUpWindow, execute: work)
    }

    /// Ends the gesture: performs anything still pending and arms chaining.
    private func finalize() {
        finalizeWork?.cancel()
        finalizeWork = nil
        restWork?.cancel()
        guard var g = gesture else { return }
        gesture = nil
        overlay.hide()
        hud.hide()
        guard !g.strokeActive else { return }
        if let o = g.seq.expire() { perform(o, on: g.target) }
        guard case .window(let win) = g.target else { return }
        switch g.session.outcome {
        case .minimize, .close, .quitApp, .toggleFullScreen, .fullScreenOnScreen, .moveSpace, .none: chained = nil
        default: chain(win, at: g.anchor)
        }
    }

    private func cancelGesture() {
        finalizeWork?.cancel()
        restWork?.cancel()
        gesture = nil
        overlay.hide()
        hud.hide()
    }

    // MARK: Pinch

    private let pinchThreshold: CGFloat = 0.25

    private func pinchKind(_ total: CGFloat) -> PinchRules.Kind? {
        total <= -pinchThreshold ? .inward : (total >= pinchThreshold ? .outward : nil)
    }

    private func targetID(_ t: Target) -> String {
        switch t {
        case .window(let w): return "w\(CFHash(w))"
        case .dock(let app): return "d\(app.processIdentifier)"
        case .menubar: return "m"
        }
    }

    /// What a pinch of `kind`, the `count`-th in a row, does on `target`.
    private func pinchRule(_ target: Target, _ kind: PinchRules.Kind, _ count: Int, flags: CGEventFlags)
        -> (content: TooltipContent?, action: () -> Void, waits: Bool)? {
        switch target {
        case .window(let win):
            let role = ModifierRole(flags: flags.rawValue)
            let dirs = wm.screenDirections(for: win)
            let full = wm.isFullScreen(win)
            let r = PinchRules.window(kind, count: count, general: role == .general, screenModifier: role == .screen,
                                      otherScreen: dirs.count == 1 ? dirs.first : nil, isFullScreen: full)
            return (TooltipContent(r.action, isFullScreen: full), { [weak self] in
                self?.wm.apply(r.action, to: win)
                self?.chained = nil
            }, r.waits)
        case .dock(let app):
            let r = PinchRules.dock(kind, count: count)
            return (TooltipContent(r.action), { [weak self] in _ = self?.wm.perform(r.action, on: app) }, r.waits)
        case .menubar:
            return nil
        }
    }

    private func handleMagnify(_ event: CGEvent) -> Bool {
        guard let ns = NSEvent(cgEvent: event) else { return false }
        if ns.phase.contains(.began) {
            guard gesture?.strokeActive != true, let t = target(at: event.location, hold: true) else { return false }
            if case .menubar = t { return false }
            if gesture != nil { finalize() }
            pinchWork?.cancel()
            for action in pinchRepeats.begin(at: now) { action() }
            pinch = (t, 0, nil, event.flags)
            return true
        }
        guard var p = pinch else { return false }
        if ns.phase.contains(.changed) {
            p.total += ns.magnification
            var content: TooltipContent?
            if let kind = pinchKind(p.total) {
                // A repeat of the pinch still waiting counts as the second one.
                let key = PinchKey(kind: kind, target: targetID(p.target))
                let count = pinchRepeats.kind == key && pinchRepeats.pending != nil ? pinchRepeats.count + 1 : 1
                content = pinchRule(p.target, kind, count, flags: p.flags)?.content
            }
            if content != p.shown {
                p.shown = content
                if let content {
                    haptic()
                    hud.show(content, at: event.location)
                } else {
                    hud.hide()
                }
            }
            pinch = p
        } else if ns.phase.contains(.ended) || ns.phase.contains(.cancelled) {
            pinch = nil
            hud.hide()
            let kind = ns.phase.contains(.ended) ? pinchKind(p.total) : nil
            let key = kind.map { PinchKey(kind: $0, target: targetID(p.target)) }
            let actions = pinchRepeats.end(key, at: now) { [self] k, n in
                pinchRule(p.target, k.kind, n, flags: p.flags).map { ($0.action, $0.waits) }
            }
            for action in actions { action() }
            if let d = pinchRepeats.deadline, pinchRepeats.pending != nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self, let action = self.pinchRepeats.expire(at: self.now) else { return }
                    action()
                }
                pinchWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, d - now), execute: work)
            }
        }
        return true
    }

    // MARK: Double tap (Smart Zoom)

    private func handleSmartMagnify(_ event: CGEvent) -> Bool {
        guard gesture?.strokeActive != true, pinch == nil else { return false }
        let point = event.location
        if let win = wm.titlebarWindow(at: point) {
            haptic()
            // Swish: "Double tap with the general modifier to hide all windows of an application."
            if ModifierRole(flags: event.flags.rawValue) == .general, let pid = win.pid,
               let app = NSRunningApplication(processIdentifier: pid) {
                hud.show(.badge(.hide), at: point, hideAfter: 0.7)
                wm.perform(.hide(others: false), on: app)
                return true
            }
            hud.show(.badge(.center), at: point, hideAfter: 0.7)
            wm.unsnapOrCenter(win)
            chain(win, at: point)
            return true
        }
        if Prefs.dockGestures, let app = wm.dockApp(at: point) {
            haptic()
            let action = DockAction.hide(others: event.flags.contains(.maskShift))
            hud.show(.badge(.hide), at: point, hideAfter: 0.7)
            wm.perform(action, on: app)
            return true
        }
        return false
    }

    // MARK: Keyboard

    /// One snap step on the frontmost window, chaining like repeated presses.
    func keyboardStep(_ dir: Direction, moveScreen: Bool) {
        guard Prefs.enabled, let win = wm.frontmostWindow() else { NSSound.beep(); return }
        let outcome = moveScreen ? .moveScreen(dir) : Grammar.next(from: wm.state(of: win), step: dir, grid: Prefs.grid)
        guard outcome != .none else { return }
        if outcome != .minimize, let f = wm.previewFrame(outcome, for: win) { overlay.flash(f, from: win.frame) }
        if let c = TooltipContent(outcome, grid: Prefs.grid, isFullScreen: wm.isFullScreen(win)) {
            hud.show(c, at: NSEvent.mouseLocation.quartz, hideAfter: 0.7)
        }
        wm.apply(outcome, to: win)
    }

    func keyboardCenter() {
        guard Prefs.enabled, let win = wm.frontmostWindow() else { NSSound.beep(); return }
        hud.show(.badge(.center), at: NSEvent.mouseLocation.quartz, hideAfter: 0.7)
        wm.unsnapOrCenter(win)
    }

    private func haptic() {
        guard Prefs.haptics else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

private extension NSPoint {
    /// Cocoa screen point → Quartz (top-left) point.
    var quartz: CGPoint { CGPoint(x: x, y: Screens.primaryHeight - y) }
}
