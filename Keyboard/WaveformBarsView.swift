import UIKit

/// Symmetrical 7-bar acoustic waveform animated via GPU-composited `CGAffineTransform` (zero 31 Hz Auto Layout solver churn).
@MainActor
final class WaveformBarsView: UIView {
    private let barCount = 7
    private let maxBarHeight: CGFloat = 30
    private var bars: [UIView] = []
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
            NSLayoutConstraint.activate([
                bar.widthAnchor.constraint(equalToConstant: 3.5),
                bar.heightAnchor.constraint(equalToConstant: maxBarHeight),
            ])
            let idleHeight = max(4, 10 * envelopeWeights[idx])
            bar.transform = CGAffineTransform(scaleX: 1.0, y: idleHeight / maxBarHeight)
            bars.append(bar)
            stack.addArrangedSubview(bar)
        }
    }

    func update(rms: Float) {
        let target = CGFloat(min(1.0, max(0.14, pow(Double(rms) * 6.0, 0.68))))
        smoothedLevel = smoothedLevel * 0.45 + target * 0.55
        phase += 0.65

        for idx in 0..<barCount {
            let ripple = 0.80 + 0.20 * sin(phase + CGFloat(idx) * 0.95)
            let h = max(4, smoothedLevel * maxBarHeight * envelopeWeights[idx] * ripple)
            bars[idx].transform = CGAffineTransform(scaleX: 1.0, y: h / maxBarHeight)
        }
    }

    func reset() {
        smoothedLevel = 0.12
        phase = 0
        for idx in 0..<barCount {
            let idleHeight = max(4, 10 * envelopeWeights[idx])
            bars[idx].transform = CGAffineTransform(scaleX: 1.0, y: idleHeight / maxBarHeight)
        }
    }
}
