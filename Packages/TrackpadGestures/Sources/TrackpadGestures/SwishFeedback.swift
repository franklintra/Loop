import AppKit
import QuartzCore
import TrackpadGesturesCore

/// Swish's colours (its asset catalog): the accent blue of the target cell, the
/// grey of the rest of the screen, and macOS's traffic-light colours for the
/// window actions.
enum SwishColor {
    static let accent = NSColor(srgbRed: 0.149, green: 0.525, blue: 0.996, alpha: 1)
    static let inactiveDark = NSColor(srgbRed: 0.251, green: 0.251, blue: 0.251, alpha: 1)
    static let inactiveLight = NSColor(srgbRed: 0.753, green: 0.753, blue: 0.753, alpha: 1)
    static let minimize = NSColor(srgbRed: 1.0, green: 0.635, blue: 0.176, alpha: 1)
    static let close = NSColor(srgbRed: 1.0, green: 0.376, blue: 0.341, alpha: 1)
    static let fullScreen = NSColor(srgbRed: 0.161, green: 0.788, blue: 0.247, alpha: 1)

    static var isDark: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
    static var inactive: NSColor { isDark ? inactiveDark : inactiveLight }
}

/// What Swish's tooltip shows at the pointer.
enum TooltipContent: Equatable {
    /// A miniature screen with the target area filled in blue (unit rect,
    /// top-left origin), divided into the gesture's grid.
    case snap(CGRect, columns: Int, rows: Int)
    /// A round badge for a window or app action.
    case badge(Badge)
    /// An arrow: screens, spaces, cycling windows.
    case arrow(Direction)

    enum Badge: Equatable {
        case minimize, unminimize, close, quit, enterFullScreen, exitFullScreen, center, hide, newWindow
    }

    init?(_ outcome: Outcome, grid: Grid = .halves, isFullScreen: Bool = false) {
        switch outcome {
        case .none: return nil
        case .layout(let l), .layoutOnScreen(let l, _):
            // Thirds, sixths and ninths are drawn on their own grid, whatever
            // grid the gesture started in; full-screen layouts on the gesture's.
            let dims: (columns: Int, rows: Int)
            switch l {
            case .ninth: dims = (3, 3)
            case .cells(_, _, _, _, let c, let r): dims = (c, r)
            case .topLeftSixth, .topCenterSixth, .topRightSixth,
                 .bottomLeftSixth, .bottomCenterSixth, .bottomRightSixth: dims = (3, 2)
            default: dims = grid.dimensions
            }
            self = .snap(l.unit, columns: dims.columns, rows: dims.rows)
        case .moveScreen(let d), .moveSpace(let d): self = .arrow(d)
        case .minimize, .minimizeAll: self = .badge(.minimize)
        case .unminimizeAll: self = .badge(.unminimize)
        case .restore: self = .badge(.center)
        case .toggleFullScreen: self = .badge(isFullScreen ? .exitFullScreen : .enterFullScreen)
        case .fullScreenOnScreen: self = .badge(.enterFullScreen)
        case .close: self = .badge(.close)
        case .quitApp: self = .badge(.quit)
        }
    }

    init?(_ action: DockAction) {
        switch action {
        case .none: return nil
        case .minimize: self = .badge(.minimize)
        case .unminimize: self = .badge(.unminimize)
        case .cycle(let forward): self = .arrow(forward ? .right : .left)
        case .quit: self = .badge(.quit)
        case .newWindow: self = .badge(.newWindow)
        case .hide: self = .badge(.hide)
        }
    }
}

/// Swish's tooltip: it sits where the pointer is (the pointer hides while it
/// shows) and shows either a miniature 4:3 screen, dark grey with the target
/// cell in blue, or a round action badge in traffic-light colours. Each step
/// of the gesture updates it in place with a short eased animation; it fades
/// out when the gesture ends. Base size 72 × 54 pt, scaled by Tooltip size.
final class SwishTooltip {
    private let panel: NSPanel
    private let root = CALayer()
    private let bezel = CALayer()
    private let cell = CALayer()
    private let lines = CAShapeLayer()
    private let glyph = CAShapeLayer()
    private var visible = false
    private var content: TooltipContent?
    private var hideWork: DispatchWorkItem?

    private static let base = CGSize(width: 72, height: 54)
    /// Room for the shadow around the bezel.
    private static let margin: CGFloat = 14

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]

        let view = NSView()
        view.wantsLayer = true
        view.layer = root
        panel.contentView = view

        bezel.cornerCurve = .continuous
        bezel.masksToBounds = true
        bezel.borderWidth = 0.5
        let shadowHost = CALayer()
        shadowHost.shadowColor = NSColor.black.cgColor
        shadowHost.shadowOpacity = 0.35
        shadowHost.shadowRadius = 6
        shadowHost.shadowOffset = CGSize(width: 0, height: -2)
        shadowHost.addSublayer(bezel)
        root.addSublayer(shadowHost)
        bezel.addSublayer(cell)
        bezel.addSublayer(lines)
        bezel.addSublayer(glyph)
        lines.lineWidth = 1
        lines.fillColor = nil
        // Dividers switch at once; only the blue cell glides.
        lines.actions = ["path": NSNull(), "strokeColor": NSNull()]
        glyph.lineCap = .round
        glyph.lineJoin = .round
    }

    /// Shows or updates the tooltip centred on `point` (Quartz coordinates).
    func show(_ content: TooltipContent, at point: CGPoint, hideAfter: TimeInterval? = nil) {
        guard Prefs.showTooltip else { return }
        hideWork?.cancel()
        let scale = Prefs.tooltipScale
        let size: CGSize
        switch content {
        case .snap, .arrow: size = CGSize(width: Self.base.width * scale, height: Self.base.height * scale)
        case .badge: size = CGSize(width: 46 * scale, height: 46 * scale)
        }
        let m = Self.margin * scale
        let frameSize = CGSize(width: size.width + 2 * m, height: size.height + 2 * m)
        let cocoa = NSPoint(x: point.x, y: Screens.primaryHeight - point.y)
        let origin = NSPoint(x: (cocoa.x - frameSize.width / 2).rounded(), y: (cocoa.y - frameSize.height / 2).rounded())

        let animate = visible && self.content != nil && sameShape(self.content!, content)
        CATransaction.begin()
        CATransaction.setDisableActions(!animate)
        CATransaction.setAnimationDuration(0.15)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        panel.setFrame(NSRect(origin: origin, size: frameSize), display: false)
        root.frame = CGRect(origin: .zero, size: frameSize)
        bezel.superlayer?.frame = CGRect(x: m, y: m, width: size.width, height: size.height)
        bezel.frame = CGRect(origin: .zero, size: size)
        layout(content, in: size)
        CATransaction.commit()
        self.content = content

        if !visible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.1; panel.animator().alphaValue = 1 }
            visible = true
            // The tooltip stands in for the pointer while the fingers are down.
            if Prefs.hideCursor, hideAfter == nil { CursorHider.hide() }
        }
        if let hideAfter {
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: work)
        }
    }

    func hide() {
        hideWork?.cancel()
        hideWork = nil
        CursorHider.show()
        guard visible else { return }
        visible = false
        content = nil
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; panel.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in
            guard let self, !self.visible else { return }
            self.panel.orderOut(nil)
        })
    }

    private func sameShape(_ a: TooltipContent, _ b: TooltipContent) -> Bool {
        switch (a, b) {
        case (.snap, .snap), (.badge, .badge), (.arrow, .arrow): return true
        default: return false
        }
    }

    private func layout(_ content: TooltipContent, in size: CGSize) {
        let dark = SwishColor.isDark
        let s = size.height
        glyph.path = nil
        glyph.lineWidth = 0
        glyph.fillColor = nil
        glyph.strokeColor = nil
        glyph.frame = CGRect(origin: .zero, size: size)
        lines.frame = CGRect(origin: .zero, size: size)
        lines.path = nil
        bezel.borderColor = NSColor.white.withAlphaComponent(dark ? 0.12 : 0.35).cgColor

        switch content {
        case .snap(let unit, let columns, let rows):
            bezel.cornerRadius = s * 0.25
            bezel.backgroundColor = SwishColor.inactive.cgColor
            cell.isHidden = false
            cell.backgroundColor = SwishColor.accent.cgColor
            // Unit rects are top-left based; layers here are bottom-left based.
            cell.frame = CGRect(x: unit.minX * size.width, y: (1 - unit.maxY) * size.height,
                                width: unit.width * size.width, height: unit.height * size.height)
            // Thirds, sixths and ninths: faint cell dividers so the 3 × 2 or
            // 3 × 3 grid is readable (2 × 2 stays plain, as in Swish).
            if columns > 2 || rows > 2 {
                lines.strokeColor = (dark ? NSColor.white.withAlphaComponent(0.16)
                                          : NSColor.black.withAlphaComponent(0.14)).cgColor
                lines.path = path { m in
                    for c in 1..<max(1, columns) {
                        let x = (size.width * CGFloat(c) / CGFloat(columns)).rounded() + 0.5
                        m.move(to: CGPoint(x: x, y: 0)); m.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    for r in 1..<max(1, rows) {
                        let y = (size.height * CGFloat(r) / CGFloat(rows)).rounded() + 0.5
                        m.move(to: CGPoint(x: 0, y: y)); m.addLine(to: CGPoint(x: size.width, y: y))
                    }
                }
            }
        case .arrow(let d):
            bezel.cornerRadius = s * 0.25
            bezel.backgroundColor = SwishColor.inactive.cgColor
            cell.isHidden = true
            glyph.path = arrowPath(d, in: size)
            glyph.fillColor = SwishColor.accent.cgColor
        case .badge(let b):
            bezel.cornerRadius = s / 2
            cell.isHidden = true
            let darkGlyph = NSColor.black.withAlphaComponent(0.62).cgColor
            // Filled badge: coloured circle, dark glyph. "Inverted" badge:
            // dark circle tinted with the colour, glyph in the colour.
            func filled(_ c: NSColor) { bezel.backgroundColor = c.cgColor; glyph.strokeColor = darkGlyph; glyph.fillColor = darkGlyph }
            func inverted(_ c: NSColor) {
                let base = NSColor(srgbRed: 0.16, green: 0.16, blue: 0.16, alpha: 1)
                bezel.backgroundColor = (base.blended(withFraction: 0.18, of: c) ?? base).cgColor
                glyph.strokeColor = c.cgColor
                glyph.fillColor = c.cgColor
            }
            glyph.lineWidth = s * 0.09
            switch b {
            case .minimize:
                filled(SwishColor.minimize)
                glyph.fillColor = nil
                glyph.path = path { $0.move(to: p(0.3, 0.5, s)); $0.addLine(to: p(0.7, 0.5, s)) }
            case .unminimize:
                inverted(SwishColor.minimize)
                glyph.fillColor = nil
                glyph.path = plusPath(s)
            case .close:
                inverted(SwishColor.close)
                glyph.fillColor = nil
                glyph.path = crossPath(s)
            case .quit:
                filled(SwishColor.close)
                glyph.fillColor = nil
                glyph.path = crossPath(s)
            case .enterFullScreen:
                filled(SwishColor.fullScreen)
                glyph.strokeColor = nil
                glyph.lineWidth = 0
                glyph.path = zoomPath(s)
            case .exitFullScreen:
                inverted(SwishColor.fullScreen)
                glyph.strokeColor = nil
                glyph.lineWidth = 0
                glyph.path = zoomPath(s)
            case .center:
                inverted(SwishColor.accent)
                glyph.fillColor = nil
                glyph.lineWidth = s * 0.07
                glyph.path = path {
                    $0.addEllipse(in: CGRect(x: s * 0.27, y: s * 0.27, width: s * 0.46, height: s * 0.46))
                    $0.addEllipse(in: CGRect(x: s * 0.44, y: s * 0.44, width: s * 0.12, height: s * 0.12))
                }
            case .hide:
                inverted(NSColor.white)
                glyph.strokeColor = nil
                glyph.lineWidth = 0
                glyph.path = path { $0.addEllipse(in: CGRect(x: s * 0.4, y: s * 0.4, width: s * 0.2, height: s * 0.2)) }
            case .newWindow:
                inverted(SwishColor.fullScreen)
                glyph.fillColor = nil
                glyph.path = plusPath(s)
            }
        }
    }

    private func p(_ x: CGFloat, _ y: CGFloat, _ s: CGFloat) -> CGPoint { CGPoint(x: x * s, y: y * s) }
    private func path(_ build: (CGMutablePath) -> Void) -> CGPath { let m = CGMutablePath(); build(m); return m }
    private func plusPath(_ s: CGFloat) -> CGPath {
        path { $0.move(to: p(0.3, 0.5, s)); $0.addLine(to: p(0.7, 0.5, s)); $0.move(to: p(0.5, 0.3, s)); $0.addLine(to: p(0.5, 0.7, s)) }
    }
    private func crossPath(_ s: CGFloat) -> CGPath {
        path { $0.move(to: p(0.33, 0.33, s)); $0.addLine(to: p(0.67, 0.67, s)); $0.move(to: p(0.33, 0.67, s)); $0.addLine(to: p(0.67, 0.33, s)) }
    }
    /// The green button's glyph: two triangles pointing to opposite corners.
    private func zoomPath(_ s: CGFloat) -> CGPath {
        path {
            $0.move(to: p(0.28, 0.72, s)); $0.addLine(to: p(0.28, 0.36, s)); $0.addLine(to: p(0.64, 0.72, s)); $0.closeSubpath()
            $0.move(to: p(0.72, 0.28, s)); $0.addLine(to: p(0.72, 0.64, s)); $0.addLine(to: p(0.36, 0.28, s)); $0.closeSubpath()
        }
    }
    /// A solid arrow centred in the bezel, pointing in `d` (screen directions).
    private func arrowPath(_ d: Direction, in size: CGSize) -> CGPath {
        let h = size.height
        let shaft = h * 0.16, head = h * 0.42, len = h * 0.62
        let m = CGMutablePath()
        // Arrow pointing right, centred on the origin.
        m.move(to: CGPoint(x: -len / 2, y: -shaft / 2))
        m.addLine(to: CGPoint(x: len / 2 - head * 0.55, y: -shaft / 2))
        m.addLine(to: CGPoint(x: len / 2 - head * 0.55, y: -head / 2))
        m.addLine(to: CGPoint(x: len / 2, y: 0))
        m.addLine(to: CGPoint(x: len / 2 - head * 0.55, y: head / 2))
        m.addLine(to: CGPoint(x: len / 2 - head * 0.55, y: shaft / 2))
        m.addLine(to: CGPoint(x: -len / 2, y: shaft / 2))
        m.closeSubpath()
        let angle: CGFloat
        switch d {
        case .right: angle = 0
        case .up: angle = .pi / 2
        case .left: angle = .pi
        case .down: angle = -.pi / 2
        }
        var t = CGAffineTransform(translationX: size.width / 2, y: h / 2).rotated(by: angle)
        return m.copy(using: &t) ?? m
    }
}

/// Swish's live tooltip: "a full-size animated and translucent preview" of
/// where the window lands. It grows out of the window's own frame on the
/// first step and glides (eased, no spring) to each new target.
final class LivePreview {
    private let window: NSWindow
    private let blur = NSVisualEffectView()
    /// A view (not a bare sublayer) so it resizes with every frame step of
    /// the glide, from a small window up to the whole screen.
    private let tint = NSView()
    private var visible = false

    init() {
        window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .floating
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]

        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 12
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true
        blur.layer?.borderWidth = 1
        blur.alphaValue = 0.9
        blur.autoresizingMask = [.width, .height]
        tint.wantsLayer = true
        tint.autoresizingMask = [.width, .height]
        blur.addSubview(tint)
        window.contentView = blur
    }

    /// `target` and `from` use global top-left coordinates. `from` is the
    /// window's current frame, where the preview starts on its first step.
    func show(_ target: CGRect, from: CGRect?) {
        guard Prefs.showPreview else { return }
        tint.layer?.backgroundColor = SwishColor.accent.withAlphaComponent(0.22).cgColor
        blur.layer?.borderColor = SwishColor.accent.withAlphaComponent(0.55).cgColor
        let frame = Screens.flip(target)
        if visible {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(frame, display: true)
            }
            return
        }
        let start = from.map(Screens.flip) ?? frame
        window.setFrame(start, display: true)
        tint.frame = blur.bounds
        window.alphaValue = 0
        window.orderFrontRegardless()
        visible = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().alphaValue = 1
            window.animator().setFrame(frame, display: true)
        }
    }

    private var flashWork: DispatchWorkItem?

    /// Briefly shows the target frame (keyboard shortcuts).
    func flash(_ target: CGRect, from: CGRect?) {
        show(target, from: from)
        flashWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        flashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func hide() {
        flashWork?.cancel()
        flashWork = nil
        guard visible else { return }
        visible = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, !self.visible else { return }
            self.window.orderOut(nil)
        })
    }
}

/// Hides the pointer while a gesture tooltip is up. A background app may only
/// hide the cursor after it sets the window server's "SetsCursorInBackground"
/// connection property. Hide and show calls are balanced here.
enum CursorHider {
    private typealias ConnectionFunc = @convention(c) () -> Int32
    private typealias SetPropertyFunc = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    private static var hidden = false
    private static var prepared = false

    private static func prepare() -> Bool {
        if prepared { return true }
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let conn = dlsym(handle, "_CGSDefaultConnection") ?? dlsym(handle, "SLSMainConnectionID"),
              let set = dlsym(handle, "CGSSetConnectionProperty") ?? dlsym(handle, "SLSSetConnectionProperty") else {
            return false
        }
        let cid = unsafeBitCast(conn, to: ConnectionFunc.self)()
        _ = unsafeBitCast(set, to: SetPropertyFunc.self)(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        prepared = true
        return true
    }

    static func hide() {
        guard !hidden, prepare() else { return }
        CGDisplayHideCursor(CGMainDisplayID())
        hidden = true
    }

    static func show() {
        guard hidden else { return }
        CGDisplayShowCursor(CGMainDisplayID())
        hidden = false
    }
}
