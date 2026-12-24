import Foundation

public struct AudioChunk: Equatable, Sendable {
    public var pcm16kMono: Data
    public var rmsLevel: Double
    public var capturedTimestampMs: Int64

    public init(pcm16kMono: Data, rmsLevel: Double, capturedTimestampMs: Int64) {
        self.pcm16kMono = pcm16kMono
        self.rmsLevel = rmsLevel
        self.capturedTimestampMs = capturedTimestampMs
    }

    public init(pcm16kMono: Data, timestampMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.pcm16kMono = pcm16kMono
        self.rmsLevel = Self.computeRMS(pcm16kMono)
        self.capturedTimestampMs = timestampMs
    }

    public static func computeRMS(_ pcm16: Data) -> Double {
        let sampleCount = pcm16.count / 2
        guard sampleCount > 0 else { return 0 }
        var sumSquares = 0.0
        let bytes = [UInt8](pcm16)
        var i = 0
        while i + 1 < bytes.count {
            let raw = UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)
            let sample = Int16(bitPattern: raw)
            let normalized = Double(sample) / 32768.0
            sumSquares += normalized * normalized
            i += 2
        }
        return sqrt(sumSquares / Double(sampleCount))
    }
}

public enum AudioSampleEncoding: Sendable {
    case int16
    case float32
}

public enum PCM16kConverter {
    /// Converts interleaved PCM (int16 or float32) at any sample rate/channel count into
    /// 16 kHz, mono, little-endian signed 16-bit PCM using linear resampling.
    public static func convertTo16kMonoPCM16(
        raw: Data,
        encoding: AudioSampleEncoding,
        channels: Int,
        sampleRate: Double
    ) -> Data {
        guard channels > 0, sampleRate > 0, !raw.isEmpty else { return Data() }
        let bytesPerSample: Int
        switch encoding {
        case .int16: bytesPerSample = 2
        case .float32: bytesPerSample = 4
        }
        let frameBytes = bytesPerSample * channels
        let inputFrames = raw.count / frameBytes
        guard inputFrames > 0 else { return Data() }

        var mono = [Float](repeating: 0, count: inputFrames)
        raw.withUnsafeBytes { rawBuffer in
            for frame in 0..<inputFrames {
                var sum: Float = 0
                for channel in 0..<channels {
                    let offset = frame * frameBytes + channel * bytesPerSample
                    switch encoding {
                    case .int16:
                        let rawSample = rawBuffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
                        let sample = Int16(bitPattern: rawSample)
                        sum += Float(sample) / 32768.0
                    case .float32:
                        let sample = rawBuffer.loadUnaligned(fromByteOffset: offset, as: Float.self)
                        sum += sample
                    }
                }
                mono[frame] = sum / Float(channels)
            }
        }

        let outputFrames = max(1, Int((Double(inputFrames) * 16000.0 / sampleRate).rounded()))
        var output = Data()
        output.reserveCapacity(outputFrames * 2)
        let ratio = sampleRate / 16000.0
        for i in 0..<outputFrames {
            let pos = Double(i) * ratio
            let i0 = min(Int(pos), inputFrames - 1)
            let i1 = min(i0 + 1, inputFrames - 1)
            let frac = Float(pos - Double(i0))
            let value = mono[i0] * (1.0 - frac) + mono[i1] * frac
            let scaled = Int((value * 32767.0).rounded())
            let clamped = Int16(clamping: scaled)
            let bitPattern = UInt16(bitPattern: clamped)
            output.append(UInt8(bitPattern & 0xFF))
            output.append(UInt8((bitPattern >> 8) & 0xFF))
        }
        return output
    }
}

public struct ChunkAssembler {
    public let chunkBytes: Int
    private var buffer = Data()

    public init(chunkBytes: Int = 3200) {
        self.chunkBytes = max(2, chunkBytes)
    }

    public mutating func append(_ pcm16kMono: Data) -> [AudioChunk] {
        buffer.append(pcm16kMono)
        var chunks: [AudioChunk] = []
        while buffer.count >= chunkBytes {
            let chunk = Data(buffer.prefix(chunkBytes))
            buffer = Data(buffer.dropFirst(chunkBytes))
            chunks.append(AudioChunk(pcm16kMono: chunk))
        }
        return chunks
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }
}
