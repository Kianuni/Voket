import UIKit

/// Refined symmetrical 7-bar acoustic waveform designed to sit cleanly inside the central recording circle.
@MainActor
final class WaveformBarsView: UIView {
    private let barCount = 7
    private var bars: [UIView] = []
    private var heightConstraints: [NSLayoutConstraint] = []
    private let envelopeWeights: [CGFloat] = [0.42, 0.72, 0.92, 1.0, 0.92, 0.72, 0.42]
    private var smoothedLevel: CGFloat = 0.12
    private var phase: CGFloat = 0

    var barColor: UIColor = .white {
        didSet {
            bars.forEach { $0.backgroundColor = barColor }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        setupBars()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isUserInteractionEnabled = false
        setupBars()
    }

    private func setupBars() {
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.alignment = .center
        stack.distribution = .equalSpacing
        stack.spacing = 4
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        for idx in 0..<barCount {
            let bar = UIView()
            bar.backgroundColor = barColor
            bar.layer.cornerRadius = 1.75
            bar.isUserInteractionEnabled = false
            bar.translatesAutoresizingMaskIntoConstraints = false
            let initialHeight = max(4, 10 * envelopeWeights[idx])
            let hConstraint = bar.heightAnchor.constraint(equalToConstant: initialHeight)
            NSLayoutConstraint.activate([
                bar.widthAnchor.constraint(equalToConstant: 3.5),
                hConstraint,
            ])
            bars.append(bar)
            heightConstraints.append(hConstraint)
            stack.addArrangedSubview(bar)
        }
    }

    func update(rms: Float) {
        let target = CGFloat(min(1.0, max(0.14, pow(Double(rms) * 6.0, 0.68))))
        smoothedLevel = smoothedLevel * 0.45 + target * 0.55
        phase += 0.65

        let maxHeight: CGFloat = 30
        for idx in 0..<barCount {
            let ripple = 0.80 + 0.20 * sin(phase + CGFloat(idx) * 0.95)
            let h = max(4, smoothedLevel * maxHeight * envelopeWeights[idx] * ripple)
            heightConstraints[idx].constant = h
        }
    }

    func reset() {
        smoothedLevel = 0.12
        phase = 0
        for idx in 0..<barCount {
            heightConstraints[idx].constant = max(4, 10 * envelopeWeights[idx])
        }
    }

    /// Renders a crisp tiny 5-bar brand waveform mark for the top-left header.
    static func makeBrandGlyphImage(pointSize: CGFloat = 15, tintColor: UIColor = .label) -> UIImage {
        let size = CGSize(width: pointSize + 3, height: pointSize)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            tintColor.setFill()
            let barW: CGFloat = 2.0
            let gap: CGFloat = 1.7
            let heights: [CGFloat] = [0.36, 0.72, 1.0, 0.72, 0.36]
            let totalW = CGFloat(heights.count) * barW + CGFloat(heights.count - 1) * gap
            let startX = (size.width - totalW) / 2.0
            for (i, ratio) in heights.enumerated() {
                let h = max(3, size.height * ratio)
                let x = startX + CGFloat(i) * (barW + gap)
                let y = (size.height - h) / 2.0
                let path = UIBezierPath(roundedRect: CGRect(x: x, y: y, width: barW, height: h), cornerRadius: barW / 2)
                ctx.cgContext.addPath(path.cgPath)
                ctx.cgContext.fillPath()
            }
        }.withRenderingMode(.alwaysTemplate)
    }
}
