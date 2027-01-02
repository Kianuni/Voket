import AudioToolbox
import Foundation
import XCTest

final class AudioEncodingTests: XCTestCase {
    func testWAVHeaderAndPayloadIntegrity() {
        var pcm = Data(count: 640) // 320 Int16 samples = 20 ms at 16 kHz
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                samples[i] = Int16(1200).littleEndian
            }
        }

        let wav = WAVEncoder.encodeWAV(pcmData: pcm)
        XCTAssertEqual(wav.count, 44 + pcm.count)
        XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 12..<16), encoding: .ascii), "fmt ")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")

        let sampleRate = wav.subdata(in: 24..<28).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let dataSize = wav.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        XCTAssertEqual(sampleRate, 16_000)
        XCTAssertEqual(dataSize, UInt32(pcm.count))
        XCTAssertEqual(WAVEncoder.durationSeconds(pcmByteCount: pcm.count), 0.02, accuracy: 0.0001)
    }

    func testHardwareM4ACompressionShrinksUploadPayload() throws {
        // 2 seconds of 440 Hz tone at 16 kHz = 64,000 bytes raw PCM
        let sampleCount = 32_000
        var pcm = Data(count: sampleCount * 2)
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let val = sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0) * 12_000.0
                samples[i] = Int16(val).littleEndian
            }
        }

        let wav = WAVEncoder.encodeWAV(pcmData: pcm)
        let compact = WAVEncoder.encodeCompactUploadPayload(pcmData: pcm, allowAAC: true)
        XCTAssertEqual(compact.fileExtension, "m4a")
        XCTAssertEqual(compact.mimeType, "audio/mp4")
        // Verify ISO BMFF `ftyp` container signature at bytes 4..<8 and >10x size reduction (64 KB -> ~5 KB)
        XCTAssertEqual(String(data: compact.data.subdata(in: 4..<8), encoding: .ascii), "ftyp")
        XCTAssertLessThan(compact.data.count, wav.count / 8)

        // Verify the compacted M4A container decodes cleanly back to the full 32,000 audio frames via AudioToolbox
        let verifyURL = FileManager.default.temporaryDirectory.appendingPathComponent("verify-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: verifyURL) }
        try compact.data.write(to: verifyURL)
        var readRef: ExtAudioFileRef?
        XCTAssertEqual(ExtAudioFileOpenURL(verifyURL as CFURL, &readRef), noErr)
        let reader = try XCTUnwrap(readRef)
        defer { ExtAudioFileDispose(reader) }
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        XCTAssertEqual(
            ExtAudioFileSetProperty(
                reader,
                kExtAudioFileProperty_ClientDataFormat,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
                &clientFormat
            ),
            noErr
        )
        var decodedBuf = Data(count: sampleCount * 4)
        var decodedFrames = UInt32(sampleCount * 2)
        let readStatus: OSStatus = decodedBuf.withUnsafeMutableBytes { raw in
            let ab = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: ab)
            return ExtAudioFileRead(reader, &decodedFrames, &abl)
        }
        XCTAssertEqual(readStatus, noErr)
        XCTAssertEqual(Int(decodedFrames), sampleCount)
    }

    func testSilenceDetectionAndTrimming() {
        let totalSamples = 40_000
        var pcm = Data(count: totalSamples * 2)
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 16_000..<24_000 {
                samples[i] = Int16(3500).littleEndian
            }
        }

        XCTAssertTrue(WAVEncoder.hasAudibleSpeech(pcm))
        XCTAssertFalse(WAVEncoder.hasAudibleSpeech(Data(count: 16_000 * 2)))
        XCTAssertFalse(WAVEncoder.hasAudibleSpeech(Data(count: 400)))

        let trimmed = WAVEncoder.trimmedPCM(pcm, keepPaddingMs: 100)
        XCTAssertEqual(trimmed.count, 11_200 * 2)
    }

    func testPipelineLazySingleFormatSelectionAndM4ALatencyBudget() {
        var s = VoketSettings.defaultSettings()

        s.applyPreset(.dashscopeBeijing)
        XCTAssertTrue(CloudDictationPipeline.prefersWAVOnly(for: s))

        s.applyPreset(.dashscopeLiveStream)
        XCTAssertTrue(CloudDictationPipeline.prefersWAVOnly(for: s))

        s.applyPreset(.openAI)
        XCTAssertFalse(CloudDictationPipeline.prefersWAVOnly(for: s))
        s.pipelineMode = .directMultimodal
        XCTAssertTrue(CloudDictationPipeline.prefersWAVOnly(for: s))

        s.applyPreset(.geminiDirect)
        XCTAssertFalse(CloudDictationPipeline.prefersWAVOnly(for: s))

        s.applyPreset(.groqFast)
        XCTAssertFalse(CloudDictationPipeline.prefersWAVOnly(for: s))

        s.applyPreset(.siliconFlowSenseVoice)
        XCTAssertFalse(CloudDictationPipeline.prefersWAVOnly(for: s))

        // Verify hardware AAC M4A encoding latency budget for 2s 16kHz mono PCM stays fast (< 100 ms even on CI runners)
        let sampleCount = 32_000
        var pcm = Data(count: sampleCount * 2)
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                samples[i] = Int16(sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0) * 10_000.0).littleEndian
            }
        }
        // Warm up AudioToolbox encoder path once, then measure steady-state dictation latency
        _ = WAVEncoder.encodeCompactUploadPayload(pcmData: pcm, allowAAC: true)
        let start = ContinuousClock.now
        let encoded = WAVEncoder.encodeCompactUploadPayload(pcmData: pcm, allowAAC: true)
        let elapsed = start.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

        XCTAssertEqual(encoded.fileExtension, "m4a")
        XCTAssertLessThan(ms, 100.0, "Hardware M4A encode took \(ms) ms, exceeding 100 ms latency budget")
    }

    func testPCMSpoolBuffer90SecondLongRecordingMmapAndZeroCopyEncode() throws {
        let spoolDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcm-spool-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: spoolDir) }

        let spool = PCMSpoolBuffer(directoryURL: spoolDir)

        // Stream 90 seconds (1,440,000 samples = 2,880,000 bytes = 2.88 MB) in 1,024-byte AudioWorklet packets:
        // [0..<10s silence] + [10s..<80s 440 Hz tone] + [80s..<90s silence]
        let totalSamples = 90 * 16_000
        let packetSamples = 512 // 1,024 bytes per 32 ms AudioWorklet packet
        var sampleCursor = 0

        while sampleCursor < totalSamples {
            let count = min(packetSamples, totalSamples - sampleCursor)
            var packet = Data(count: count * 2)
            let base = sampleCursor
            packet.withUnsafeMutableBytes { raw in
                let dst = raw.bindMemory(to: Int16.self)
                for i in 0..<count {
                    let globalIdx = base + i
                    if globalIdx >= 10 * 16_000 && globalIdx < 80 * 16_000 {
                        let v = sin(2.0 * .pi * 440.0 * Double(globalIdx) / 16_000.0) * 9_000.0
                        dst[i] = Int16(v).littleEndian
                    } else {
                        dst[i] = 0
                    }
                }
            }
            spool.append(packet)
            // Heap staging buffer MUST flush at 16 KB and never accumulate multi-megabyte PCM in dirty RAM
            XCTAssertLessThan(spool.currentStagingBytesForTesting, PCMSpoolBuffer.flushThresholdBytes)
            sampleCursor += count
        }

        XCTAssertEqual(spool.totalByteCount, 2_880_000)

        let snapshot = spool.finalizeMappedSnapshot()
        XCTAssertEqual(snapshot.data.count, 2_880_000)
        XCTAssertEqual(spool.currentStagingBytesForTesting, 0)

        // Zero-copy slice trim: sin(0)=0 at idx 160,000 so firstVoiceSample=160,001..1,279,999 (1,119,999) + 2*1,600 padding = 1,123,199 samples = 2,246,398 bytes
        let trimmed = WAVEncoder.trimmedPCM(snapshot.data, keepPaddingMs: 100)
        XCTAssertEqual(trimmed.count, 2_246_398)
        // Non-zero startIndex proves `trimmedPCM` returned a zero-copy slice over the mmap buffer rather than malloc-copying!
        XCTAssertGreaterThan(trimmed.startIndex, 0)

        // Chunked 32 KB streaming hardware M4A encode over the 70.2s zero-copy mmap slice
        let m4a = try XCTUnwrap(WAVEncoder.encodeM4A(pcmData: trimmed))
        XCTAssertLessThan(m4a.count, 320_000) // >7x compression (~250 KB vs 2.25 MB raw)
        XCTAssertEqual(String(data: m4a.subdata(in: 4..<8), encoding: .ascii), "ftyp")

        snapshot.cleanup()
        let remainingFiles = (try? FileManager.default.contentsOfDirectory(at: spoolDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(remainingFiles.isEmpty)
    }

    func testSIMDScanUnalignedSlicesAndInt16MinBoundaries() {
        // Test SIMD 32-sample block boundaries, scalar tail, Int16.min (-32768) without overflow, and odd-byte slice alignment
        let sampleCount = 3_213 // >= 0.20s, non-multiple of 32 so both SIMD and scalar tail execute
        for targetIdx in [0, 1, 31, 32, 33, 63, 64, sampleCount - 2, sampleCount - 1] {
            var backing = Data(count: sampleCount * 2 + 1)
            // Odd slice startIndex = 1 to verify unaligned SIMD loads never trap
            let byteOffset = 1 + targetIdx * 2
            let minLE = Int16.min.littleEndian
            withUnsafeBytes(of: minLE) { raw in
                backing[byteOffset] = raw[0]
                backing[byteOffset + 1] = raw[1]
            }
            let slice = backing[1..<(1 + sampleCount * 2)]
            XCTAssertTrue(WAVEncoder.hasAudibleSpeech(slice), "Missed Int16.min at index \(targetIdx)")
            let trimmed = WAVEncoder.trimmedPCM(slice, silenceThreshold: 220, keepPaddingMs: 0)
            XCTAssertEqual(trimmed.count, 2, "Expected exact single-sample trim at index \(targetIdx)")
        }
    }

    func testHighPassFilterAttenuatesDCAndRumbleWhilePreservingSpeech() {
        let sampleCount = 8_000 // 0.5s @ 16 kHz
        func makeSignal(_ generator: (Int) -> Double) -> Data {
            var data = Data(count: sampleCount * 2)
            data.withUnsafeMutableBytes { raw in
                let dst = raw.bindMemory(to: Int16.self)
                for i in 0..<sampleCount {
                    dst[i] = Int16(max(-32768.0, min(32767.0, generator(i).rounded()))).littleEndian
                }
            }
            return data
        }
        func rmsTail(_ data: Data) -> Double {
            let startSample = 1_600 // skip initial transient
            var sumSq = 0.0
            let count = sampleCount - startSample
            data.withUnsafeBytes { raw in
                for i in startSample..<sampleCount {
                    let s = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)))
                    sumSq += s * s
                }
            }
            return sqrt(sumSq / Double(count))
        }

        // 1. Pure DC offset (+8000) -> collapses near zero
        let dcFiltered = PCM16HighPassFilter.filter(makeSignal { _ in 8_000.0 })
        XCTAssertLessThan(rmsTail(dcFiltered), 20.0)

        // 2. 25 Hz rumble -> strongly attenuated (> 10 dB down)
        let rumble = makeSignal { i in 10_000.0 * sin(2.0 * .pi * 25.0 * Double(i) / 16_000.0) }
        let rumbleFiltered = PCM16HighPassFilter.filter(rumble)
        XCTAssertLessThan(rmsTail(rumbleFiltered) / rmsTail(rumble), 0.30)

        // 3. 500 Hz speech band -> preserved (> 95% amplitude) and chunked stream matches one-shot exactly
        let speech = makeSignal { i in 10_000.0 * sin(2.0 * .pi * 500.0 * Double(i) / 16_000.0) }
        let oneShot = PCM16HighPassFilter.filter(speech)
        XCTAssertGreaterThan(rmsTail(oneShot) / rmsTail(speech), 0.95)

        var streaming = PCM16HighPassFilter()
        var stitched = Data()
        var offset = 0
        while offset < speech.count {
            let end = min(speech.count, offset + 1_024)
            stitched.append(streaming.process(speech[offset..<end]))
            offset = end
        }
        XCTAssertEqual(stitched, oneShot)
    }

    func testPCMNormalizerLiftsQuietAudioWithoutClippingAndSkipsNormalVolume() {
        let sampleCount = 4_000
        func makeSine(amplitude: Double) -> Data {
            var data = Data(count: sampleCount * 2)
            data.withUnsafeMutableBytes { raw in
                let dst = raw.bindMemory(to: Int16.self)
                for i in 0..<sampleCount {
                    dst[i] = Int16((amplitude * sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0)).rounded()).littleEndian
                }
            }
            return data
        }
        func peakAbs(_ data: Data) -> Int {
            var peak = 0
            data.withUnsafeBytes { raw in
                for i in 0..<(data.count / 2) {
                    let s = abs(Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))))
                    if s > peak { peak = s }
                }
            }
            return peak
        }

        // Quiet WebKit mic (~ -35 dBFS, amp 800) -> lifted cleanly (~+12 dB, ~4x) without clipping
        let quiet = makeSine(amplitude: 800)
        let boosted = PCM16Normalizer.normalize(quiet)
        XCTAssertGreaterThan(boosted.appliedGainDB, 10.0)
        XCTAssertLessThanOrEqual(boosted.appliedGainDB, 12.01)
        XCTAssertGreaterThan(peakAbs(boosted.data), 2_800)
        XCTAssertLessThanOrEqual(peakAbs(boosted.data), 29_300)

        // Normal speech (~ -12 dBFS, amp 12_000) -> zero-copy untouched
        let normal = makeSine(amplitude: 12_000)
        let untouched = PCM16Normalizer.normalize(normal)
        XCTAssertEqual(untouched.appliedGainDB, 0.0)
        XCTAssertEqual(untouched.data, normal)
    }
}
