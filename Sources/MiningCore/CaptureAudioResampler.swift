import AVFoundation

/// Converts successive capture packets with one sample-rate converter per input format.
public final class CaptureAudioResampler {
    private let converter: AVAudioConverter
    private var scratch: AVAudioPCMBuffer?
    private var outputBuffer: AVAudioPCMBuffer?
    private var finished = false

    public let inputFormat: AVAudioFormat
    /// Time still held by the converter before the next packet's first input frame.
    public private(set) var bufferedDuration: TimeInterval = 0

    public init(inputFormat: AVAudioFormat) throws {
        let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0,
              let converter = AVAudioConverter(from: inputFormat, to: target) else {
            throw MiningError.message("Cannot convert the game's audio format.")
        }
        // The default stereo-to-mono channel map only keeps the left channel.
        converter.downmix = inputFormat.channelCount > 1
        self.inputFormat = inputFormat
        self.converter = converter
    }

    public func convert(_ input: AVAudioPCMBuffer) throws -> [Float] {
        guard input.frameLength > 0 else { return [] }
        guard !finished, input.format == inputFormat else {
            throw MiningError.message("Cannot prepare the game's audio for conversion.")
        }
        let samples = try render(input)
        bufferedDuration += Double(input.frameLength) / inputFormat.sampleRate
            - Double(samples.count) / converter.outputFormat.sampleRate
        return samples
    }

    /// Drain delayed samples once, before a discontinuity, format change or stop.
    public func finish() throws -> [Float] {
        guard !finished else { return [] }
        finished = true
        bufferedDuration = 0
        guard outputBuffer != nil else { return [] }
        return try render(nil)
    }

    private func render(_ input: AVAudioPCMBuffer?) throws -> [Float] {
        let outputFormat = converter.outputFormat
        let frameCount = input?.frameLength ?? 0
        let capacity = AVAudioFrameCount(ceil(Double(frameCount) * outputFormat.sampleRate / inputFormat.sampleRate)) + 32
        if (outputBuffer?.frameCapacity ?? 0) < capacity {
            outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
        }
        guard let output = outputBuffer, let channel = output.floatChannelData?[0] else {
            throw MiningError.message("Cannot prepare the game's audio for conversion.")
        }

        var consumed: AVAudioFrameCount = 0
        var samples: [Float] = []
        var conversionError: NSError?
        var result: AVAudioConverterOutputStatus
        repeat {
            output.frameLength = 0
            result = converter.convert(to: output, error: &conversionError) { requested, status in
                guard let input else { status.pointee = .endOfStream; return nil }
                let count = min(requested, input.frameLength - consumed)
                guard count > 0, let part = self.inputFrames(input, offset: consumed, count: count) else {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed += count
                status.pointee = .haveData
                return part
            }
            if let conversionError { throw conversionError }
            guard result != .error, result != .haveData || output.frameLength > 0 else {
                throw MiningError.message("Cannot convert the game's audio samples.")
            }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
        } while result == .haveData

        guard consumed == frameCount else {
            throw MiningError.message("Audio conversion did not consume the full capture packet.")
        }
        return samples
    }

    private func inputFrames(_ input: AVAudioPCMBuffer, offset: AVAudioFrameCount, count: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if count == input.frameLength { return input }

        // A capture packet can span several converter requests. Preserve its unread frames.
        if (scratch?.frameCapacity ?? 0) < count {
            scratch = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: input.frameLength)
        }
        guard let scratch else { return nil }
        scratch.frameLength = count
        let bytesPerFrame = Int(inputFormat.streamDescription.pointee.mBytesPerFrame)
        let sourceBuffers = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(scratch.mutableAudioBufferList)
        for (source, destination) in zip(sourceBuffers, destinationBuffers) {
            guard let sourceData = source.mData, let destinationData = destination.mData else { return nil }
            destinationData.copyMemory(from: sourceData.advanced(by: Int(offset) * bytesPerFrame),
                                       byteCount: Int(count) * bytesPerFrame)
        }
        return scratch
    }
}
