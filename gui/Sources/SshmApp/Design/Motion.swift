import AppKit
import QuartzCore

/// One place for how things move. Everything animated in the app goes through
/// here, so timing stays consistent and "Reduce motion" turns it all down at
/// once.
enum Motion {
    /// Honour System Settings › Accessibility › Display › Reduce motion.
    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    static let quick: TimeInterval = 0.16
    static let standard: TimeInterval = 0.28
    static let slow: TimeInterval = 0.36

    /// Fast out of the gate, long soft landing: the curve iOS uses for
    /// navigation and sheets.
    static let ease = CAMediaTimingFunction(controlPoints: 0.2, 0.85, 0.25, 1)

    /// A critically-damped-ish spring: settles quickly with the faintest overshoot.
    static func spring(_ keyPath: String, from: Any?, to: Any?,
                       stiffness: CGFloat = 340, damping: CGFloat = 26) -> CASpringAnimation {
        let a = CASpringAnimation(keyPath: keyPath)
        a.fromValue = from
        a.toValue = to
        a.mass = 1
        a.stiffness = stiffness
        a.damping = damping
        a.initialVelocity = 0
        a.duration = a.settlingDuration
        return a
    }

    /// A scale (and optional offset) about the centre of a view's layer. AppKit
    /// anchors layers at their origin, so a bare scale would shrink a view
    /// toward its corner.
    static func centred(_ view: NSView, scale: CGFloat, dx: CGFloat = 0, dy: CGFloat = 0)
        -> CATransform3D {
        let w = view.bounds.width, h = view.bounds.height
        var t = CATransform3DMakeTranslation(w / 2 + dx, h / 2 + dy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return CATransform3DTranslate(t, -w / 2, -h / 2, 0)
    }

    // MARK: - appearing

    /// Fade a new view in while it rises into place, like a message arriving.
    static func appear(_ view: NSView, rise: CGFloat = 12, scale: CGFloat = 1,
                       delay: TimeInterval = 0) {
        guard !reduced else { return }
        view.wantsLayer = true
        // hold it invisible until layout has given it a size to animate in
        view.alphaValue = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            view.superview?.layoutSubtreeIfNeeded()
            view.alphaValue = 1
            guard let layer = view.layer else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = standard
            fade.timingFunction = ease
            layer.add(fade, forKey: "appear.fade")
            layer.add(spring("transform",
                             from: centred(view, scale: scale, dy: -rise),
                             to: CATransform3DIdentity), forKey: "appear.move")
        }
    }

    /// Bring a list of views in one after another.
    static func stagger(_ views: [NSView], step: TimeInterval = 0.035) {
        for (i, v) in views.prefix(14).enumerated() {
            appear(v, rise: 10, delay: Double(i) * step)
        }
    }

    // MARK: - touch feedback

    /// The slight give of a button under a finger.
    static func press(_ view: NSView, down: Bool, scale: CGFloat = 0.96) {
        guard !reduced, let layer = view.layer else { return }
        let from = layer.presentation()?.transform ?? layer.transform
        let to = down ? centred(view, scale: scale) : CATransform3DIdentity
        layer.transform = to
        layer.add(spring("transform", from: from, to: to,
                         stiffness: down ? 600 : 380, damping: down ? 40 : 22),
                  forKey: "press")
    }

    /// A quick bounce to confirm something happened (sent, copied).
    static func pop(_ view: NSView, scale: CGFloat = 1.08) {
        guard !reduced, let layer = view.layer else { return }
        layer.add(spring("transform", from: centred(view, scale: scale),
                         to: CATransform3DIdentity, stiffness: 420, damping: 18),
                  forKey: "pop")
    }

    // MARK: - layout and content

    /// Run constraint or visibility changes and animate the layout that results.
    static func layout(_ root: NSView?, duration: TimeInterval = standard,
                       _ changes: () -> Void, completion: (() -> Void)? = nil) {
        guard !reduced, let root, root.window != nil else {
            changes()
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = ease
            ctx.allowsImplicitAnimation = true
            changes()
            root.layoutSubtreeIfNeeded()
        }, completionHandler: completion)
    }

    /// Cross-fade whatever changes inside a view next (a label's text, an icon).
    static func crossfade(_ view: NSView, duration: TimeInterval = quick) {
        guard !reduced, let layer = view.layer else { return }
        let t = CATransition()
        t.type = .fade
        t.duration = duration
        t.timingFunction = ease
        layer.add(t, forKey: "crossfade")
    }

    /// Show or hide with a fade and a small scale, for buttons that come and go.
    static func setVisible(_ view: NSView, _ visible: Bool, in container: NSView?) {
        guard view.isHidden == visible else { return }
        guard !reduced, view.window != nil else { view.isHidden = !visible; return }
        if visible {
            view.alphaValue = 0
            layout(container, duration: quick) {
                view.isHidden = false
                view.animator().alphaValue = 1
            }
            pop(view, scale: 0.9)
        } else {
            layout(container, duration: quick) {
                view.animator().alphaValue = 0
                view.isHidden = true
            }
        }
    }

    // MARK: - navigation

    enum Navigation { case push, pop, fade }

    /// Animate the swap of a container's content: a new page sliding over from
    /// the right, the old one uncovered on the way back, or a plain fade.
    static func navigate(_ container: NSView, _ kind: Navigation) {
        guard !reduced, container.window != nil else { return }
        container.wantsLayer = true
        let t = CATransition()
        switch kind {
        case .push:
            t.type = .moveIn
            t.subtype = .fromRight
            t.duration = slow
        case .pop:
            t.type = .reveal
            t.subtype = .fromLeft
            t.duration = slow
        case .fade:
            t.type = .fade
            t.duration = quick
        }
        t.timingFunction = ease
        container.layer?.add(t, forKey: "navigate")
    }

    // MARK: - ongoing

    /// A slow breathing glow for "something is in progress".
    static func pulse(_ view: NSView, _ on: Bool) {
        guard let layer = view.layer else { return }
        layer.removeAnimation(forKey: "pulse")
        guard on, !reduced else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 1
        a.toValue = 0.35
        a.duration = 0.8
        a.autoreverses = true
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(a, forKey: "pulse")
    }

    /// Scroll a clip view to a point with a decelerating glide.
    static func scroll(_ scrollView: NSScrollView, to point: NSPoint, animated: Bool,
                       completion: (() -> Void)? = nil) {
        let clip = scrollView.contentView
        guard animated, !reduced, scrollView.window != nil else {
            clip.scroll(to: point)
            scrollView.reflectScrolledClipView(clip)
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = standard
            ctx.timingFunction = ease
            clip.animator().setBoundsOrigin(point)
        } completionHandler: {
            scrollView.reflectScrolledClipView(clip)
            completion?()
        }
    }
}

/// Three dots that bounce in turn while Claude is thinking.
final class TypingDots: NSView {
    private var dots: [CALayer] = []
    private var animating = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        for i in 0..<3 {
            let d = CALayer()
            d.frame = CGRect(x: CGFloat(i) * 11, y: 4, width: 7, height: 7)
            d.cornerRadius = 3.5
            layer?.addSublayer(d)
            dots.append(d)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 30),
            heightAnchor.constraint(equalToConstant: 18),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        tint()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        tint()
        // layer animations are dropped when a view leaves its window
        if window != nil && animating { animating = false; start() }
    }
    private func tint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dots.forEach { $0.backgroundColor = Text.muted.cgColor }
        }
    }

    func start() {
        guard !animating else { return }
        animating = true
        for (i, d) in dots.enumerated() {
            let group = CAAnimationGroup()
            let move = CAKeyframeAnimation(keyPath: "transform.translation.y")
            move.values = [0, 5, 0, 0]
            move.keyTimes = [0, 0.25, 0.5, 1]
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0.45, 1, 0.45, 0.45]
            fade.keyTimes = [0, 0.25, 0.5, 1]
            group.animations = Motion.reduced ? [fade] : [move, fade]
            group.duration = 1.1
            group.repeatCount = .infinity
            group.beginTime = CACurrentMediaTime() + Double(i) * 0.14
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            d.opacity = 0.45
            d.add(group, forKey: "bounce")
        }
    }

    func stop() {
        animating = false
        dots.forEach { $0.removeAnimation(forKey: "bounce") }
    }
}
