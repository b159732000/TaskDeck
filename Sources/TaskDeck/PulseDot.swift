import AppKit
import SwiftUI
import TaskDeckCore

/// Status dot with an optional slow expanding ring — the only ambient motion
/// in the app, reserved for "an AI CLI is open in this terminal". Shared by
/// the pane header and the tab strip, which show the same dot for a pane.
///
/// The ring is a Core Animation layer animation (`PulseRing`), not a SwiftUI
/// `repeatForever`. Animating `.frame` + stroke colour in SwiftUI re-ran
/// layout for the ring and re-diffed the whole window's display list on every
/// frame (~120/s) — ~30% of a core all day with two AI panes open. A
/// CAAnimation is ticked by the render server; the main thread does nothing
/// per frame, and an occluded window costs nothing at all.
struct PulseDot: View {
    let color: SwiftUI.Color
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            PulseRing(color: color, active: active && !reduceMotion)
            Circle().fill(color).frame(width: 7, height: 7)
        }
        .frame(width: PulseRingView.size, height: PulseRingView.size)
    }
}

extension PulseDot {
    /// A pane's process dot: grey = not started, green = alive, teal + the
    /// slow ring = an AI CLI is open in it, red = the pane exited.
    init(pane info: PaneInfo?, aiOpen: Bool) {
        let color: SwiftUI.Color
        if let info {
            color = info.running ? (aiOpen ? Theme.Lane.ai : Theme.good) : Theme.crit
        } else {
            color = Theme.text4
        }
        self.init(color: color, active: aiOpen && info?.running == true)
    }
}

/// The expanding ring behind `PulseDot`: a 1.5 pt stroked circle scaled
/// 7 → 17 pt while fading 0.6 → 0 over 1.8 s, repeating. Invisible (model
/// opacity 0, no animation attached) while `active` is false.
private struct PulseRing: NSViewRepresentable {
    let color: SwiftUI.Color
    let active: Bool

    func makeNSView(context: Context) -> PulseRingView { PulseRingView() }

    func updateNSView(_ view: PulseRingView, context: Context) {
        view.apply(color: NSColor(color), active: active)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PulseRingView,
                      context: Context) -> CGSize? {
        CGSize(width: PulseRingView.size, height: PulseRingView.size)
    }
}

private final class PulseRingView: NSView {
    static let size: CGFloat = 17
    static let dotSize: CGFloat = 7
    private static let animationKey = "pulse"

    private let ring = CAShapeLayer()
    private var active = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        ring.fillColor = nil
        ring.lineWidth = 1.5
        ring.opacity = 0
        ring.bounds = CGRect(x: 0, y: 0, width: Self.size, height: Self.size)
        ring.path = CGPath(ellipseIn: ring.bounds.insetBy(dx: 0.75, dy: 0.75), transform: nil)
        // No implicit 0.25 s fades when the model colour/opacity/position change.
        ring.actions = ["opacity": NSNull(), "strokeColor": NSNull(), "position": NSNull(),
                        "transform": NSNull(), "contentsScale": NSNull()]
        layer?.addSublayer(ring)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.size, height: Self.size) }

    /// Decoration only: clicks fall through to the pane header's tap gesture.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if ring.superlayer == nil { layer?.addSublayer(ring) }
        ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
        syncContentsScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncContentsScale()
    }

    private func syncContentsScale() {
        ring.contentsScale = window?.backingScaleFactor ?? 2
    }

    func apply(color: NSColor, active: Bool) {
        ring.strokeColor = color.cgColor
        guard active != self.active else { return }
        self.active = active
        if active {
            ring.add(Self.makePulse(), forKey: Self.animationKey)
        } else {
            ring.removeAnimation(forKey: Self.animationKey)
        }
    }

    private static func makePulse() -> CAAnimation {
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = dotSize / size
        scale.toValue = 1.0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.6
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        for animation in [scale, fade] { animation.duration = 1.8 }
        group.duration = 1.8
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.repeatCount = .infinity
        return group
    }
}
