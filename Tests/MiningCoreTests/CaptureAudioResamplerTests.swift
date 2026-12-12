import AVFoundation
import Foundation
import Testing
@testable import MiningCore

@Test func converterDelayDoesNotTurnJitterIntoMissingAudio() throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    let resampler = try CaptureAudioResampler(inputFormat: format)
    let packet = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
    packet.frameLength = 480
    for channel in 0..<2 {
        packet.floatChannelData?[channel].initialize(repeating: 0, count: 480)
    }
    let origin = Date(timeIntervalSince1970: 1000)
    var timeline = CaptureAudioTimeline()
    for seconds in [0.0, 0.07, 0.02] {
        let delay = resampler.bufferedDuration
        let samples = try resampler.convert(packet)
        let adjustment = try timeline.align(sampleCount: samples.count, at: origin.addingTimeInterval(seconds - delay))
        #expect(adjustment.silenceSamples == 0)
        #expect(adjustment.trimmedSamples == 0)
    }
    let tail = try resampler.finish()
    _ = try timeline.align(sampleCount: tail.count, at: origin.addingTimeInterval(0.03 - Double(tail.count) / 16000))
    #expect(timeline.sampleCount == 480)
    #expect(resampler.bufferedDuration == 0)
}

@Test(arguments: [false, true]) func dialogueFromEitherStereoChannelSurvivesMonoCapture(interleaved: Bool) throws {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: interleaved))
    func tone(left: Float, right: Float) throws -> [Float] {
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        input.frameLength = 480
        let channels = try #require(input.floatChannelData)
        for i in 0..<480 {
            let sample = Float(0.25 * sin(2 * .pi * 500 * Double(i) / 48_000))
            channels[0][i * input.stride] = left * sample
            channels[1][i * input.stride] = right * sample
        }
        let converter = try CaptureAudioResampler(inputFormat: format)
        let samples = try converter.convert(input) + converter.finish()
        #expect(samples.count == 160)
        #expect(try converter.finish().isEmpty)
        return samples
    }

    let left = try tone(left: 1, right: 0), right = try tone(left: 0, right: 1)
    let centered = try tone(left: 1, right: 1)
    #expect(left.count == right.count && right.count == centered.count)
    #expect(try #require(right.map(abs).max()) > 0.1)
    #expect(zip(left, right).allSatisfy { abs($0 - $1) < 0.00001 })
    #expect(zip(left, centered).allSatisfy { abs($0 * 2 - $1) < 0.00001 })
}

@Test(arguments: [false, true]) func captureResamplingPreservesTheWaveformAcrossPacketSizes(interleaved: Bool) throws {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: interleaved))
    let unevenSizes = Array(repeating: [480, 4921, 4097, 102, 4800], count: 20).flatMap { $0 }
    let totalFrames = unevenSizes.reduce(0, +)
    let waveform = (0..<totalFrames).map { frame in
        let time = Double(frame) / format.sampleRate
        return Float(0.2 * sin(2 * .pi * 433 * time) + 0.1 * sin(2 * .pi * 1207 * time))
    }

    func resample(_ packetSizes: [Int]) throws -> [Float] {
        let resampler = try CaptureAudioResampler(inputFormat: format)
        var start = 0
        var samples: [Float] = []
        for size in packetSizes {
            let packet = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(size)))
            packet.frameLength = AVAudioFrameCount(size)
            let buffers = UnsafeMutableAudioBufferListPointer(packet.mutableAudioBufferList)
            for (bufferIndex, buffer) in buffers.enumerated() {
                let data = try #require(buffer.mData).assumingMemoryBound(to: Float.self)
                let channels = Int(buffer.mNumberChannels)
                for frame in 0..<size {
                    for channel in 0..<channels {
                        data[frame * channels + channel] = waveform[start + frame] * (bufferIndex + channel == 0 ? 1 : 0.5)
                    }
                }
            }
            samples.append(contentsOf: try resampler.convert(packet))
            start += size
        }
        samples.append(contentsOf: try resampler.finish())
        return samples
    }

    let reference = try resample(Array(repeating: 480, count: totalFrames / 480))
    let uneven = try resample(unevenSizes)
    #expect(reference.count == totalFrames / 3)
    #expect(uneven.count == reference.count)
    let peakDifference = zip(uneven, reference).reduce(Float.zero) { max($0, abs($1.0 - $1.1)) }
    #expect(peakDifference < 0.00001)
}
