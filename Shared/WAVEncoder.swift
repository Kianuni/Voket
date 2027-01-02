import AudioToolbox
import Foundation

public struct EncodedAudioPayload: Sendable, Equatable {
    public let data: Data
    public let mimeType: String
    public let fileExtension: String
    /// Format identifier used in OpenAI `input_audio.format` ("wav" or "mp3"; note OpenAI Chat input_audio prefers "wav").
    public let openAIInputAudioFormat: String
}

/// Utilities for working with 16 kHz mono Int16 PCM captured from `WebAudioCapture`.
public enum WAVEncoder {
    public static let sampleRate: Int = 16_000
    public static let channels: Int = 1
    public static let bitsPerSample: Int = 16
    public static let bytesPerSample: Int = 2
    /// Caps in-extension audio buffering at 120 seconds (~3.84 MB) to stay safely under iOS keyboard memory limits.
    public static let maxDurationSeconds: Double = 120.0
    public static let maxPCMBytes: Int = Int(maxDurationSeconds) * sampleRate * bytesPerSample

    public static func durationSeconds(pcmByteCount: Int, sampleRate: Int = Self.sampleRate) -> Double {
        guard sampleRate > 0 else { return 0 }
        let sampleCount = pcmByteCount / bytesPerSample
        return Double(sampleCount) / Double(sampleRate)
    }

    /// Checks whether the recording is long enough and contains non-silent energy worth uploading.
    public static func hasAudibleSpeech(
        _ pcmData: Data,
        sampleRate: Int = Self.sampleRate,
        minDurationSeconds: Double = 0.18,
        minPeakAmplitude: Int16 = 160
    ) -> Bool {
        guard durationSeconds(pcmByteCount: pcmData.count, sampleRate: sampleRate) >= minDurationSeconds else {
            return false
        }
        let sampleCount = pcmData.count / bytesPerSample
        guard sampleCount > 0 else { return false }
        guard minPeakAmplitude > 0 else { return true }

        return pcmData.withUnsafeBytes { rawBuffer in
            findFirstLoudSample(in: rawBuffer, sampleCount: sampleCount, threshold: minPeakAmplitude) != nil
        }
    }

    /// Trims extended leading and trailing silence while preserving natural padding at both ends.
    public static func trimmedPCM(
        _ pcmData: Data,
        sampleRate: Int = Self.sampleRate,
        silenceThreshold: Int16 = 220,
        keepPaddingMs: Int = 160
    ) -> Data {
        let sampleCount = pcmData.count / bytesPerSample
        guard sampleCount > 0 else { return pcmData }
        guard silenceThreshold > 0 else { return pcmData }

        let paddingSamples = max(0, (sampleRate * keepPaddingMs) / 1000)

        var firstVoiceSample: Int?
        var lastVoiceSample: Int?

        pcmData.withUnsafeBytes { rawBuffer in
            firstVoiceSample = findFirstLoudSample(in: rawBuffer, sampleCount: sampleCount, threshold: silenceThreshold)
            guard firstVoiceSample != nil else { return }
            lastVoiceSample = findLastLoudSample(in: rawBuffer, sampleCount: sampleCount, threshold: silenceThreshold)
        }

        guard let start = firstVoiceSample, let end = lastVoiceSample, start <= end else {
            return pcmData
        }

        let paddedStart = max(0, start - paddingSamples)
        let paddedEnd = min(sampleCount - 1, end + paddingSamples)
        let startByte = paddedStart * bytesPerSample
        let endByte = (paddedEnd + 1) * bytesPerSample
        guard startByte < endByte, endByte <= pcmData.count else {
            return pcmData
        }
        // Zero-copy slice over the underlying buffer (preserves clean `mmap` backing pages without heap malloc).
        let baseStart = pcmData.startIndex
        return pcmData[(baseStart + startByte)..<(baseStart + endByte)]
    }

    /// NEON SIMD forward peak threshold scan (32 Int16 samples = 64-byte cache line per step on little-endian ARM64).
    private static func findFirstLoudSample(
        in rawBuffer: UnsafeRawBufferPointer,
        sampleCount: Int,
        threshold: Int16
    ) -> Int? {
        #if _endian(little)
        let pos = SIMD16<Int16>(repeating: threshold)
        let neg = SIMD16<Int16>(repeating: -threshold)
        var i = 0
        let limit32 = sampleCount & ~31
        while i < limit32 {
            let v0 = rawBuffer.loadUnaligned(fromByteOffset: i &* 2, as: SIMD16<Int16>.self)
            let v1 = rawBuffer.loadUnaligned(fromByteOffset: (i &+ 16) &* 2, as: SIMD16<Int16>.self)
            let m0 = (v0 .>= pos) .| (v0 .<= neg)
            let m1 = (v1 .>= pos) .| (v1 .<= neg)
            if any(m0 .| m1) {
                let end = i &+ 32
                for j in i..<end {
                    let s = rawBuffer.loadUnaligned(fromByteOffset: j &* 2, as: Int16.self)
                    if s >= threshold || s <= -threshold { return j }
                }
            }
            i &+= 32
        }
        while i < sampleCount {
            let s = rawBuffer.loadUnaligned(fromByteOffset: i &* 2, as: Int16.self)
            if s >= threshold || s <= -threshold { return i }
            i &+= 1
        }
        return nil
        #else
        let t = Int(threshold)
        for i in 0..<sampleCount {
            let s = Int(Int16(littleEndian: rawBuffer.loadUnaligned(fromByteOffset: i &* 2, as: Int16.self)))
            if abs(s) >= t { return i }
        }
        return nil
        #endif
    }

    /// NEON SIMD reverse peak threshold scan (32 Int16 samples = 64-byte cache line per step on little-endian ARM64).
    private static func findLastLoudSample(
        in rawBuffer: UnsafeRawBufferPointer,
        sampleCount: Int,
        threshold: Int16
    ) -> Int? {
        #if _endian(little)
        let pos = SIMD16<Int16>(repeating: threshold)
        let neg = SIMD16<Int16>(repeating: -threshold)
        var i = sampleCount
        while i >= 32 {
            let base = i &- 32
            let v1 = rawBuffer.loadUnaligned(fromByteOffset: (base &+ 16) &* 2, as: SIMD16<Int16>.self)
            let v0 = rawBuffer.loadUnaligned(fromByteOffset: base &* 2, as: SIMD16<Int16>.self)
            let m = (v1 .>= pos) .| (v1 .<= neg) .| (v0 .>= pos) .| (v0 .<= neg)
            if any(m) {
                var j = i &- 1
                while j >= base {
                    let s = rawBuffer.loadUnaligned(fromByteOffset: j &* 2, as: Int16.self)
                    if s >= threshold || s <= -threshold { return j }
                    j &-= 1
                }
            }
            i = base
        }
        var j = i &- 1
        while j >= 0 {
            let s = rawBuffer.loadUnaligned(fromByteOffset: j &* 2, as: Int16.self)
            if s >= threshold || s <= -threshold { return j }
            j &-= 1
        }
        return nil
        #else
        let t = Int(threshold)
        for i in stride(from: sampleCount - 1, through: 0, by: -1) {
            let s = Int(Int16(littleEndian: rawBuffer.loadUnaligned(fromByteOffset: i &* 2, as: Int16.self)))
            if abs(s) >= t { return i }
        }
        return nil
        #endif
    }

    /// Encodes 16 kHz mono Int16 PCM into compact M4A (AAC-LC ~28 kbps) purely in memory via AudioToolbox callbacks
    /// (zero temp-file disk I/O syscalls) and strips the muxer `free` padding atom in place.
    public static func encodeM4A(
        pcmData: Data,
        sampleRate: Int = Self.sampleRate,
        bitRate: UInt32 = 28_000
    ) -> Data? {
        let alignedLength = pcmData.count - (pcmData.count % bytesPerSample)
        guard alignedLength >= bytesPerSample * 160 else { return nil }
        let payload = alignedLength == pcmData.count ? pcmData : pcmData.prefix(alignedLength)

        var outputFormat = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        let memBuf = MemoryAudioFileBuffer(initialCapacity: max(8_192, alignedLength / 8 + 8_192))
        return withExtendedLifetime(memBuf) {
            let clientPtr = Unmanaged.passUnretained(memBuf).toOpaque()
            var audioFileID: AudioFileID?
            let afStatus = AudioFileInitializeWithCallbacks(
                clientPtr,
                memoryAudioFileReadProc,
                memoryAudioFileWriteProc,
                memoryAudioFileGetSizeProc,
                memoryAudioFileSetSizeProc,
                kAudioFileM4AType,
                &outputFormat,
                .eraseFile,
                &audioFileID
            )
            guard afStatus == noErr, let afID = audioFileID else {
                return nil
            }

            var extFile: ExtAudioFileRef?
            let wrapStatus = ExtAudioFileWrapAudioFileID(afID, true, &extFile)
            guard wrapStatus == noErr, let audioFile = extFile else {
                AudioFileClose(afID)
                return nil
            }

            var clientFormat = AudioStreamBasicDescription(
                mSampleRate: Float64(sampleRate),
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )

            let setClientStatus = ExtAudioFileSetProperty(
                audioFile,
                kExtAudioFileProperty_ClientDataFormat,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
                &clientFormat
            )
            guard setClientStatus == noErr else {
                ExtAudioFileDispose(audioFile)
                AudioFileClose(afID)
                return nil
            }

            // Configure target bitrate on underlying AudioConverter and notify ExtAudioFile to reload converter config.
            var converterRef: AudioConverterRef?
            var converterSize = UInt32(MemoryLayout<AudioConverterRef?>.size)
            if ExtAudioFileGetProperty(audioFile, kExtAudioFileProperty_AudioConverter, &converterSize, &converterRef) == noErr,
               let converter = converterRef {
                var targetBitRate = bitRate
                AudioConverterSetProperty(
                    converter,
                    kAudioConverterEncodeBitRate,
                    UInt32(MemoryLayout<UInt32>.size),
                    &targetBitRate
                )
                var quality = UInt32(kAudioConverterQuality_Low)
                AudioConverterSetProperty(
                    converter,
                    kAudioConverterCodecQuality,
                    UInt32(MemoryLayout<UInt32>.size),
                    &quality
                )
                var nullConfig: UnsafeRawPointer? = nil
                ExtAudioFileSetProperty(
                    audioFile,
                    kExtAudioFileProperty_ConverterConfig,
                    UInt32(MemoryLayout<UnsafeRawPointer?>.size),
                    &nullConfig
                )
            }

            let totalFrames = payload.count / bytesPerSample
            let chunkFrames = 16_384 // Stream 32 KB (1.024s) at a time so CoreAudio converter never spikes heap RAM on 120s clips
            let writeStatus: OSStatus = payload.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return -1 }
                var frameOffset = 0
                while frameOffset < totalFrames {
                    let framesThisChunk = min(chunkFrames, totalFrames - frameOffset)
                    let byteOffset = frameOffset * bytesPerSample
                    let byteCount = framesThisChunk * bytesPerSample
                    let chunkPtr = UnsafeMutableRawPointer(mutating: baseAddress.advanced(by: byteOffset))
                    let audioBuffer = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(byteCount),
                        mData: chunkPtr
                    )
                    var bufferList = AudioBufferList(mNumberBuffers: 1, mBuffers: audioBuffer)
                    let status = ExtAudioFileWrite(audioFile, UInt32(framesThisChunk), &bufferList)
                    if status != noErr {
                        return status
                    }
                    frameOffset += framesThisChunk
                }
                return noErr
            }

            let disposeStatus = ExtAudioFileDispose(audioFile)
            let closeStatus = AudioFileClose(afID)
            guard writeStatus == noErr, disposeStatus == noErr, closeStatus == noErr, memBuf.data.count > 64 else {
                return nil
            }
            compactISOContainerFreeSpaceInPlace(&memBuf.data)
            return memBuf.data
        }
    }

    /// Strips the ~24 KB `free` header-reservation padding box written by CoreAudio's M4A muxer in place
    /// and adjusts `stco` / `co64` chunk offsets with zero extra heap copies.
    private static func compactISOContainerFreeSpaceInPlace(_ data: inout Data) {
        @inline(__always)
        func readBE32(_ ptr: UnsafePointer<UInt8>, _ o: Int) -> Int {
            (Int(ptr[o]) << 24) | (Int(ptr[o + 1]) << 16) | (Int(ptr[o + 2]) << 8) | Int(ptr[o + 3])
        }
        @inline(__always)
        func readBE64(_ ptr: UnsafePointer<UInt8>, _ o: Int) -> Int {
            (readBE32(ptr, o) << 32) | (readBE32(ptr, o + 4) & 0xFFFF_FFFF)
        }
        @inline(__always)
        func writeBE32(_ ptr: UnsafeMutablePointer<UInt8>, _ o: Int, _ v: Int) {
            ptr[o] = UInt8((v >> 24) & 0xFF)
            ptr[o + 1] = UInt8((v >> 16) & 0xFF)
            ptr[o + 2] = UInt8((v >> 8) & 0xFF)
            ptr[o + 3] = UInt8(v & 0xFF)
        }
        @inline(__always)
        func writeBE64(_ ptr: UnsafeMutablePointer<UInt8>, _ o: Int, _ v: Int) {
            writeBE32(ptr, o, (v >> 32) & 0xFFFF_FFFF)
            writeBE32(ptr, o + 4, v & 0xFFFF_FFFF)
        }
        @inline(__always)
        func fourCC(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> UInt32 {
            (UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d)
        }
        let kMoov = fourCC(0x6D, 0x6F, 0x6F, 0x76)
        let kMdat = fourCC(0x6D, 0x64, 0x61, 0x74)
        let kFree = fourCC(0x66, 0x72, 0x65, 0x65)
        let kSkip = fourCC(0x73, 0x6B, 0x69, 0x70)
        let kStco = fourCC(0x73, 0x74, 0x63, 0x6F)
        let kCo64 = fourCC(0x63, 0x6F, 0x36, 0x34)
        let kTrak = fourCC(0x74, 0x72, 0x61, 0x6B)
        let kMdia = fourCC(0x6D, 0x64, 0x69, 0x61)
        let kMinf = fourCC(0x6D, 0x69, 0x6E, 0x66)
        let kStbl = fourCC(0x73, 0x74, 0x62, 0x6C)
        let kEdts = fourCC(0x65, 0x64, 0x74, 0x73)
        let kDinf = fourCC(0x64, 0x69, 0x6E, 0x66)

        @inline(__always)
        func isContainer(_ t: UInt32) -> Bool {
            t == kMoov || t == kTrak || t == kMdia || t == kMinf || t == kStbl || t == kEdts || t == kDinf
        }

        let totalCount = data.count
        var newLength = totalCount

        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let ro = UnsafePointer<UInt8>(base)

            var atoms: [(type: UInt32, start: Int, end: Int)] = []
            atoms.reserveCapacity(8)
            var offset = 0
            while offset + 8 <= totalCount {
                let size = readBE32(ro, offset)
                guard size >= 8, offset + size <= totalCount else { return }
                let type = UInt32(bitPattern: Int32(truncatingIfNeeded: readBE32(ro, offset + 4)))
                atoms.append((type, offset, offset + size))
                offset += size
            }
            guard offset == totalCount,
                  let moovIdx = atoms.firstIndex(where: { $0.type == kMoov }),
                  let mdatIdx = atoms.firstIndex(where: { $0.type == kMdat }),
                  moovIdx < mdatIdx
            else { return }

            var removedBeforeMdat = 0
            for i in 0..<mdatIdx where atoms[i].type == kFree || atoms[i].type == kSkip {
                removedBeforeMdat += (atoms[i].end - atoms[i].start)
            }
            guard removedBeforeMdat > 0 else { return }
            let oldMdatStart = atoms[mdatIdx].start

            // Validate and patch stco/co64 inside moov in place
            func patchChunkOffsets(start: Int, end: Int) -> Bool {
                var pos = start
                while pos + 8 <= end {
                    let sz = readBE32(ro, pos)
                    guard sz >= 8, pos + sz <= end else { return false }
                    let typ = UInt32(bitPattern: Int32(truncatingIfNeeded: readBE32(ro, pos + 4)))
                    if isContainer(typ) {
                        if !patchChunkOffsets(start: pos + 8, end: pos + sz) { return false }
                    } else if typ == kStco {
                        guard sz >= 16 else { return false }
                        let count = readBE32(ro, pos + 12)
                        guard count >= 0, 16 + count * 4 <= sz else { return false }
                        for idx in 0..<count {
                            let entryPos = pos + 16 + idx * 4
                            let oldVal = readBE32(ro, entryPos)
                            if oldVal >= oldMdatStart {
                                writeBE32(base, entryPos, oldVal - removedBeforeMdat)
                            }
                        }
                    } else if typ == kCo64 {
                        guard sz >= 16 else { return false }
                        let count = readBE32(ro, pos + 12)
                        guard count >= 0, 16 + count * 8 <= sz else { return false }
                        for idx in 0..<count {
                            let entryPos = pos + 16 + idx * 8
                            let oldVal = readBE64(ro, entryPos)
                            if oldVal >= oldMdatStart {
                                writeBE64(base, entryPos, oldVal - removedBeforeMdat)
                            }
                        }
                    }
                    pos += sz
                }
                return true
            }

            let moovAtom = atoms[moovIdx]
            guard patchChunkOffsets(start: moovAtom.start + 8, end: moovAtom.end) else { return }

            // Compact non-free atoms left in place via memmove
            var writePos = 0
            for atom in atoms {
                if atom.type == kFree || atom.type == kSkip { continue }
                let len = atom.end - atom.start
                if writePos != atom.start {
                    memmove(base.advanced(by: writePos), base.advanced(by: atom.start), len)
                }
                writePos += len
            }
            newLength = writePos
        }

        if newLength < data.count {
            data.count = newLength
        }
    }

    /// Produces compact M4A when supported by the target endpoint, falling back seamlessly to WAV.
    public static func encodeCompactUploadPayload(pcmData: Data, allowAAC: Bool = true) -> EncodedAudioPayload {
        if allowAAC, let m4a = encodeM4A(pcmData: pcmData) {
            return EncodedAudioPayload(
                data: m4a,
                mimeType: "audio/mp4",
                fileExtension: "m4a",
                openAIInputAudioFormat: "wav"
            )
        }
        return EncodedAudioPayload(
            data: encodeWAV(pcmData: pcmData),
            mimeType: "audio/wav",
            fileExtension: "wav",
            openAIInputAudioFormat: "wav"
        )
    }

    /// Wraps raw little-endian 16-bit PCM bytes in a standard 44-byte RIFF/WAVE header.
    public static func encodeWAV(
        pcmData: Data,
        sampleRate: Int = Self.sampleRate,
        channels: Int = Self.channels,
        bitsPerSample: Int = Self.bitsPerSample
    ) -> Data {
        let alignedLength = pcmData.count - (pcmData.count % bytesPerSample)
        let payload = alignedLength == pcmData.count ? pcmData : pcmData.prefix(alignedLength)

        let dataSize = UInt32(clamping: payload.count)
        let chunkSize = UInt32(clamping: 36 + Int(dataSize))
        let byteRate = UInt32(sampleRate * channels * (bitsPerSample / 8))
        let blockAlign = UInt16(channels * (bitsPerSample / 8))

        var header = Data(capacity: 44 + payload.count)
        header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        header.appendLittleEndian(chunkSize)
        header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        header.appendLittleEndian(UInt32(16))               // Subchunk1Size (PCM)
        header.appendLittleEndian(UInt16(1))                // AudioFormat = PCM
        header.appendLittleEndian(UInt16(channels))
        header.appendLittleEndian(UInt32(sampleRate))
        header.appendLittleEndian(byteRate)
        header.appendLittleEndian(blockAlign)
        header.appendLittleEndian(UInt16(bitsPerSample))
        header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        header.appendLittleEndian(dataSize)
        header.append(payload)
        return header
    }
}

private final class MemoryAudioFileBuffer {
    var data: Data

    init(initialCapacity: Int) {
        self.data = Data(capacity: initialCapacity)
    }
}

private func memoryAudioFileReadProc(
    _ clientData: UnsafeMutableRawPointer,
    _ inPosition: Int64,
    _ requestCount: UInt32,
    _ buffer: UnsafeMutableRawPointer,
    _ actualCount: UnsafeMutablePointer<UInt32>
) -> OSStatus {
    let store = Unmanaged<MemoryAudioFileBuffer>.fromOpaque(clientData).takeUnretainedValue()
    let pos = Int(inPosition)
    guard pos >= 0, pos < store.data.count else {
        actualCount.pointee = 0
        return kAudioFileEndOfFileError
    }
    let toRead = min(Int(requestCount), store.data.count - pos)
    store.data.withUnsafeBytes { raw in
        if let src = raw.baseAddress {
            memcpy(buffer, src.advanced(by: pos), toRead)
        }
    }
    actualCount.pointee = UInt32(toRead)
    return noErr
}

private func memoryAudioFileWriteProc(
    _ clientData: UnsafeMutableRawPointer,
    _ inPosition: Int64,
    _ requestCount: UInt32,
    _ buffer: UnsafeRawPointer,
    _ actualCount: UnsafeMutablePointer<UInt32>
) -> OSStatus {
    let store = Unmanaged<MemoryAudioFileBuffer>.fromOpaque(clientData).takeUnretainedValue()
    let pos = Int(inPosition)
    let len = Int(requestCount)
    guard pos >= 0, len >= 0 else {
        actualCount.pointee = 0
        return kAudioFilePositionError
    }
    let end = pos + len
    if end > store.data.count {
        store.data.count = end
    }
    if len > 0 {
        store.data.withUnsafeMutableBytes { raw in
            if let dst = raw.baseAddress {
                memcpy(dst.advanced(by: pos), buffer, len)
            }
        }
    }
    actualCount.pointee = requestCount
    return noErr
}

private func memoryAudioFileGetSizeProc(_ clientData: UnsafeMutableRawPointer) -> Int64 {
    let store = Unmanaged<MemoryAudioFileBuffer>.fromOpaque(clientData).takeUnretainedValue()
    return Int64(store.data.count)
}

private func memoryAudioFileSetSizeProc(_ clientData: UnsafeMutableRawPointer, _ inSize: Int64) -> OSStatus {
    let store = Unmanaged<MemoryAudioFileBuffer>.fromOpaque(clientData).takeUnretainedValue()
    let size = Int(inSize)
    guard size >= 0 else { return kAudioFilePositionError }
    store.data.count = size
    return noErr
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
