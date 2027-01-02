import Foundation

/// Lightweight 1st-order high-pass filter for 16 kHz mono Int16 PCM streams.
/// Removes DC offset, handling thumps, wind rumble, and subway low-frequency roar (< 100 Hz)
/// while leaving vocal fundamentals and consonants intact.
public struct PCM16HighPassFilter: Sendable {
    private let alpha: Float
    private var prevInput: Float = 0
    private var prevOutput: Float = 0

    public init(sampleRate: Int = WAVEncoder.sampleRate, cutoffHz: Double = 100.0) {
        let sr = max(1.0, Double(sampleRate))
        let fc = max(1.0, cutoffHz)
        let rc = 1.0 / (2.0 * Double.pi * fc)
        let dt = 1.0 / sr
        self.alpha = Float(rc / (rc + dt))
    }

    public mutating func reset() {
        prevInput = 0
        prevOutput = 0
    }

    /// Processes a chunk of little-endian Int16 PCM samples continuously across chunk boundaries.
    public mutating func process(_ pcm16: Data) -> Data {
        let sampleCount = pcm16.count / WAVEncoder.bytesPerSample
        guard sampleCount > 0 else { return pcm16 }

        var output = Data(count: sampleCount * WAVEncoder.bytesPerSample)
        let a = alpha
        var prevX = prevInput
        var prevY = prevOutput

        pcm16.withUnsafeBytes { inRaw in
            output.withUnsafeMutableBytes { outRaw in
                guard let inBase = inRaw.baseAddress, let outBase = outRaw.baseAddress else { return }
                for i in 0..<sampleCount {
                    let byteOffset = i &* 2
                    let rawSample = Int16(littleEndian: inBase.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self))
                    let x = Float(rawSample)
                    let y = a * (prevY + x - prevX)
                    prevX = x
                    prevY = y
                    let clamped = max(-32768.0, min(32767.0, y))
                    let outSample = Int16(clamped.rounded()).littleEndian
                    outBase.storeBytes(of: outSample, toByteOffset: byteOffset, as: Int16.self)
                }
            }
        }

        prevInput = prevX
        prevOutput = prevY
        return output
    }

    /// One-shot high-pass filter over a complete PCM16 buffer.
    public static func filter(
        _ pcm16: Data,
        sampleRate: Int = WAVEncoder.sampleRate,
        cutoffHz: Double = 100.0
    ) -> Data {
        var filter = PCM16HighPassFilter(sampleRate: sampleRate, cutoffHz: cutoffHz)
        return filter.process(pcm16)
    }
}

/// Peak-safe soft normalizer for HTTP batch uploads.
/// Lifts quiet WebKit captures (commonly -45 to -32 dBFS) toward -18 dBFS up to +12 dB
/// without clipping (-1 dBFS ceiling), and returns normal-volume audio zero-copy untouched.
public enum PCM16Normalizer {
    private static let targetRMSDB: Double = -18.0
    private static let quietThresholdDB: Double = -22.0
    private static let maxBoostDB: Double = 12.0
    private static let minEffectiveBoostDB: Double = 1.0
    private static let peakCeiling: Double = 29_200.0 // ~ -1.0 dBFS

    public static func normalize(_ pcm16: Data) -> (data: Data, appliedGainDB: Double) {
        let sampleCount = pcm16.count / WAVEncoder.bytesPerSample
        guard sampleCount > 0 else { return (pcm16, 0) }

        var sumSquares: Double = 0
        var maxAbs: Int = 0
        pcm16.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<sampleCount {
                let s = Int(Int16(littleEndian: base.loadUnaligned(fromByteOffset: i &* 2, as: Int16.self)))
                let a = s == Int(Int16.min) ? 32768 : abs(s)
                if a > maxAbs { maxAbs = a }
                let norm = Double(s) / 32768.0
                sumSquares += norm * norm
            }
        }

        guard maxAbs >= 160 else { return (pcm16, 0) }
        let rms = sqrt(sumSquares / Double(sampleCount))
        guard rms > 0 else { return (pcm16, 0) }
        let rmsDB = 20.0 * log10(rms)
        guard rmsDB < quietThresholdDB else { return (pcm16, 0) }

        let desiredGainDB = min(maxBoostDB, targetRMSDB - rmsDB)
        let peakLimitedGain = peakCeiling / Double(maxAbs)
        let peakLimitedDB = peakLimitedGain > 0 ? 20.0 * log10(peakLimitedGain) : 0
        let gainDB = min(desiredGainDB, peakLimitedDB)
        guard gainDB >= minEffectiveBoostDB else { return (pcm16, 0) }

        let gain = Float(pow(10.0, gainDB / 20.0))
        var output = Data(count: sampleCount * WAVEncoder.bytesPerSample)
        pcm16.withUnsafeBytes { inRaw in
            output.withUnsafeMutableBytes { outRaw in
                guard let inBase = inRaw.baseAddress, let outBase = outRaw.baseAddress else { return }
                for i in 0..<sampleCount {
                    let byteOffset = i &* 2
                    let s = Float(Int16(littleEndian: inBase.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self)))
                    let scaled = max(-32768.0, min(32767.0, s * gain))
                    let outSample = Int16(scaled.rounded()).littleEndian
                    outBase.storeBytes(of: outSample, toByteOffset: byteOffset, as: Int16.self)
                }
            }
        }
        return (output, gainDB)
    }
}
