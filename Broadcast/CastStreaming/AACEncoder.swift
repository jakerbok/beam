import AVFoundation

/// AAC-LC encoder (48 kHz stereo) for Cast Streaming: takes a continuous run of 16-bit PCM
/// and produces one ADTS-framed AAC packet per 1024 samples. The OFFER has no field for an
/// AudioSpecificConfig, so the receiver learns the format from each ADTS header (as with
/// Chrome's own AAC mirroring sender).
final class AACEncoder {
    struct Frame {
        let data: Data
        let pts: CMTime
    }

    static let sampleRate = 48_000
    static let channels = 2
    static let samplesPerFrame = 1024
    /// Apple's AAC encoder delays its output by 2112 samples (priming); stamp frames earlier
    /// by that much so the audio isn't ~44 ms late against the video.
    private static let primingSamples: Int64 = 2112

    private let inputFormat: AVAudioFormat
    private let aacFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let onError: (String) -> Void

    private var pending: [Int16] = []          // interleaved stereo samples not yet encoded
    private var origin: CMTime?                // time of the first sample ever appended
    private var packetsOut: Int64 = 0

    /// `inputFormat` must be 48 kHz, 2-channel, interleaved Int16 (AudioResampler's output).
    init?(inputFormat: AVAudioFormat, bitrate: Int, onError: @escaping (String) -> Void) {
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(Self.sampleRate), mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.samplesPerFrame), mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(Self.channels), mBitsPerChannel: 0, mReserved: 0)
        guard let aacFormat = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: inputFormat, to: aacFormat) else {
            onError("can't create AAC converter")
            return nil
        }
        converter.bitRate = bitrate
        self.inputFormat = inputFormat
        self.aacFormat = aacFormat
        self.converter = converter
        self.onError = onError
    }

    /// Appends PCM that continues straight on from the previous call (the caller fills gaps with
    /// silence). `pts` is only used for the very first buffer. Returns any finished AAC frames.
    func append(_ buffer: AVAudioPCMBuffer, pts: CMTime) -> [Frame] {
        if origin == nil { origin = pts }
        guard let samples = buffer.int16ChannelData?[0] else { return [] }
        pending.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength) * Self.channels))

        var frames: [Frame] = []
        let chunk = Self.samplesPerFrame * Self.channels
        while pending.count >= chunk {
            frames += encode(Array(pending[0..<chunk]))
            pending.removeFirst(chunk)
        }
        return frames
    }

    private func encode(_ samples: [Int16]) -> [Frame] {
        guard let pcm = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(Self.samplesPerFrame)),
              let destination = pcm.int16ChannelData?[0] else { return [] }
        pcm.frameLength = AVAudioFrameCount(Self.samplesPerFrame)
        samples.withUnsafeBufferPointer { destination.update(from: $0.baseAddress!, count: samples.count) }

        let output = AVAudioCompressedBuffer(format: aacFormat, packetCapacity: 8,
                                             maximumPacketSize: max(converter.maximumOutputPacketSize, 1536))
        var fed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if fed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return pcm
        }
        if status == .error {
            onError("AAC encode failed: \(error?.localizedDescription ?? "unknown")")
            return []
        }

        guard let descriptions = output.packetDescriptions, let origin else { return [] }
        var frames: [Frame] = []
        for index in 0..<Int(output.packetCount) {
            let description = descriptions[index]
            let start = output.data.advanced(by: Int(description.mStartOffset))
            let packet = Data(bytes: start, count: Int(description.mDataByteSize))
            let sample = packetsOut * Int64(Self.samplesPerFrame) - Self.primingSamples
            let pts = CMTimeAdd(origin, CMTime(value: sample, timescale: CMTimeScale(Self.sampleRate)))
            frames.append(Frame(data: Self.adts(packet), pts: pts))
            packetsOut += 1
        }
        return frames
    }

    /// 7-byte ADTS header (MPEG-4, no CRC, AAC-LC, 48 kHz, 2 channels) + the raw AAC packet.
    private static func adts(_ packet: Data) -> Data {
        let length = packet.count + 7
        let profile = 1            // AAC LC (object type 2) - 1
        let frequencyIndex = 3     // 48000 Hz
        let channelConfig = channels
        var header = Data(count: 7)
        header[0] = 0xFF
        header[1] = 0xF1           // sync, MPEG-4, layer 0, no CRC
        header[2] = UInt8((profile << 6) | (frequencyIndex << 2) | (channelConfig >> 2))
        header[3] = UInt8(((channelConfig & 3) << 6) | (length >> 11))
        header[4] = UInt8((length >> 3) & 0xFF)
        header[5] = UInt8(((length & 7) << 5) | 0x1F)
        header[6] = 0xFC           // buffer fullness 0x7FF (VBR), 1 raw data block
        return header + packet
    }
}
