import UIKit

// MARK: - Top-Right Frosted 3-Segment Mode Capsule

@MainActor
final class VoketModePill: UIView {
    var onSelectMode: ((PipelineMode) -> Void)?

    private let modes: [PipelineMode] = [.realtimeStreaming, .directMultimodal, .twoStage]
    private var buttons: [UIButton] = []
    private let activeThumb = UIView()
    private var thumbLeadingConstraint: NSLayoutConstraint?
    private var selectedIndex: Int = 0
    private let segmentWidth: CGFloat = 42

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
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.04
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 1)

        activeThumb.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.31, alpha: 1.0)
                : UIColor(red: 0.91, green: 0.92, blue: 0.94, alpha: 1.0)
        }
        activeThumb.layer.cornerRadius = 13
        activeThumb.layer.cornerCurve = .continuous
        activeThumb.isUserInteractionEnabled = false
        activeThumb.translatesAutoresizingMaskIntoConstraints = false
        addSubview(activeThumb)

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.alignment = .fill
        stack.distribution = .fillEqually
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
        ])

        for (index, mode) in modes.enumerated() {
            let btn = UIButton(type: .system)
            btn.tag = index
            btn.tintColor = .label
            btn.titleLabel?.font = .systemFont(ofSize: 11.5, weight: .semibold)
            switch mode {
            case .realtimeStreaming:
                btn.setImage(
                    UIImage(systemName: "waveform", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)),
                    for: .normal
                )
            case .directMultimodal:
                btn.setTitle("直出", for: .normal)
            case .twoStage:
                btn.setTitle("两段", for: .normal)
            }
            btn.addTarget(self, action: #selector(segmentTapped(_:)), for: .touchUpInside)
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.widthAnchor.constraint(equalToConstant: segmentWidth).isActive = true
            buttons.append(btn)
            stack.addArrangedSubview(btn)
        }

        let leading = activeThumb.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3)
        thumbLeadingConstraint = leading
        NSLayoutConstraint.activate([
            activeThumb.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            activeThumb.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            leading,
            activeThumb.widthAnchor.constraint(equalToConstant: segmentWidth),
        ])
        refreshColors()
    }

    func setSelectedMode(_ mode: PipelineMode, animated: Bool) {
        guard let idx = modes.firstIndex(of: mode) else { return }
        selectedIndex = idx
        thumbLeadingConstraint?.constant = 3 + CGFloat(idx) * segmentWidth
        refreshColors()
        if animated && !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.84, initialSpringVelocity: 0.35) {
                self.layoutIfNeeded()
            }
        } else {
            layoutIfNeeded()
        }
    }

    @objc private func segmentTapped(_ sender: UIButton) {
        guard sender.tag < modes.count else { return }
        let mode = modes[sender.tag]
        setSelectedMode(mode, animated: true)
        onSelectMode?(mode)
    }

    private func refreshColors() {
        for (idx, btn) in buttons.enumerated() {
            let active = (idx == selectedIndex)
            btn.tintColor = active ? .label : .secondaryLabel
            btn.setTitleColor(active ? .label : .secondaryLabel, for: .normal)
        }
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
