import UIKit

// MARK: - Top-Right Compact Single-Capsule Mode Switcher (~60pt, taps cycle supported modes)

@MainActor
final class VoketModePill: UIControl {
    var onCycleMode: (() -> Void)?

    private let contentStack = UIStackView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private var currentMode: PipelineMode = .realtimeStreaming

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.20, alpha: 0.90)
                : UIColor(white: 1.0, alpha: 0.88)
        }
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.6
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.04
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 1)

        iconView.tintColor = .label
        iconView.contentMode = .scaleAspectFit
        iconView.isUserInteractionEnabled = false

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.isUserInteractionEnabled = false

        contentStack.axis = .horizontal
        contentStack.alignment = .center
        contentStack.spacing = 4
        contentStack.isUserInteractionEnabled = false
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.addArrangedSubview(iconView)
        contentStack.addArrangedSubview(titleLabel)
        addSubview(contentStack)

        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
            contentStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        addTarget(self, action: #selector(touchDown), for: .touchDown)
        addTarget(self, action: #selector(touchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
        setSelectedMode(.realtimeStreaming, animated: false)
    }

    func setSelectedMode(_ mode: PipelineMode, animated: Bool) {
        currentMode = mode
        let symbolName: String
        let labelText: String
        switch mode {
        case .realtimeStreaming:
            symbolName = "waveform"
            labelText = "流式"
        case .directMultimodal:
            symbolName = "bolt.fill"
            labelText = "直出"
        case .twoStage:
            symbolName = "sparkles"
            labelText = "两段"
        }

        let apply = {
            self.iconView.image = UIImage(
                systemName: symbolName,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
            )
            self.titleLabel.text = labelText
        }

        if animated && !UIAccessibility.isReduceMotionEnabled {
            UIView.transition(with: contentStack, duration: 0.16, options: .transitionCrossDissolve, animations: apply)
        } else {
            apply()
        }
    }

    @objc private func touchDown() {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        UIView.animate(withDuration: 0.10) {
            self.transform = CGAffineTransform(scaleX: 0.93, y: 0.93)
        }
    }

    @objc private func touchUp() {
        if UIAccessibility.isReduceMotionEnabled {
            transform = .identity
            return
        }
        UIView.animate(withDuration: 0.18, delay: 0, usingSpringWithDamping: 0.75, initialSpringVelocity: 0.4) {
            self.transform = .identity
        }
    }

    @objc private func tapped() {
        onCycleMode?()
    }
}

// MARK: - Expanded Invisible Touch Hit Button (Keeps Visual Circle Compact While Widening Thumb Target)

@MainActor
final class ExpandedHitButton: UIButton {
    var hitEdgeInsets: UIEdgeInsets = .zero

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let expanded = bounds.inset(by: hitEdgeInsets)
        return expanded.contains(point)
    }
}

// MARK: - Vector Brand Badge (Isometric Cascading Smoked-to-Frosted Glass Panes)

@MainActor
final class VoketBrandBadgeView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let boundsRect = rect.insetBy(dx: 0.4, dy: 0.4)
        let tilePath = UIBezierPath(roundedRect: boundsRect, cornerRadius: 5.8)

        ctx.saveGState()
        tilePath.addClip()
        let space = CGColorSpaceCreateDeviceRGB()
        let bgColors = [
            UIColor(red: 0.98, green: 0.985, blue: 0.995, alpha: 1.0).cgColor,
            UIColor(red: 0.90, green: 0.92, blue: 0.95, alpha: 1.0).cgColor,
        ] as CFArray
        if let grad = CGGradient(colorsSpace: space, colors: bgColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: boundsRect.minX, y: boundsRect.minY),
                end: CGPoint(x: boundsRect.maxX, y: boundsRect.maxY),
                options: []
            )
        }
        ctx.restoreGState()

        UIColor(white: 0.0, alpha: 0.10).setStroke()
        tilePath.lineWidth = 0.55
        tilePath.stroke()

        // Draw 3 cascading isometric rhombus panes
        func panePath(center: CGPoint, hw: CGFloat, hh: CGFloat) -> UIBezierPath {
            let top = CGPoint(x: center.x, y: center.y - hh)
            let right = CGPoint(x: center.x + hw, y: center.y)
            let bottom = CGPoint(x: center.x, y: center.y + hh)
            let left = CGPoint(x: center.x - hw, y: center.y)
            let p = UIBezierPath()
            p.move(to: CGPoint(x: (left.x + top.x) / 2, y: (left.y + top.y) / 2))
            p.addQuadCurve(to: CGPoint(x: (top.x + right.x) / 2, y: (top.y + right.y) / 2), controlPoint: top)
            p.addQuadCurve(to: CGPoint(x: (right.x + bottom.x) / 2, y: (right.y + bottom.y) / 2), controlPoint: right)
            p.addQuadCurve(to: CGPoint(x: (bottom.x + left.x) / 2, y: (bottom.y + left.y) / 2), controlPoint: bottom)
            p.addQuadCurve(to: CGPoint(x: (left.x + top.x) / 2, y: (left.y + top.y) / 2), controlPoint: left)
            p.close()
            return p
        }

        let cx = rect.midX
        let cy = rect.midY
        let hw: CGFloat = 5.8
        let hh: CGFloat = 3.5

        let bottomPane = panePath(center: CGPoint(x: cx - 1.4, y: cy + 2.6), hw: hw, hh: hh)
        UIColor(red: 0.15, green: 0.17, blue: 0.20, alpha: 0.90).setFill()
        bottomPane.fill()

        let midPane = panePath(center: CGPoint(x: cx, y: cy), hw: hw, hh: hh)
        UIColor(red: 0.43, green: 0.47, blue: 0.52, alpha: 0.76).setFill()
        midPane.fill()
        UIColor(white: 1.0, alpha: 0.55).setStroke()
        midPane.lineWidth = 0.4
        midPane.stroke()

        let topPane = panePath(center: CGPoint(x: cx + 1.4, y: cy - 2.6), hw: hw, hh: hh)
        UIColor(red: 0.95, green: 0.97, blue: 0.99, alpha: 0.94).setFill()
        topPane.fill()
        UIColor(white: 1.0, alpha: 0.95).setStroke()
        topPane.lineWidth = 0.5
        topPane.stroke()
    }
}
