import CoreMedia
import VideoToolbox

/// Hardware H.264 encoder (VTCompressionSession) that hands back each frame as an
/// Annex B byte stream (start codes, SPS/PPS before every key frame), which is what
/// Cast Streaming receivers decode. Unlike AVAssetWriter, the bitrate can be changed live.
final class H264Encoder {
    struct Frame {
        let data: Data
        let isKeyFrame: Bool
        let pts: CMTime
    }

    private var session: VTCompressionSession?
    private let onFrame: (Frame) -> Void
    private let onError: (String) -> Void
    private static let startCode: [UInt8] = [0, 0, 0, 1]

    init?(width: Int, height: Int, bitrate: Int,
          onFrame: @escaping (Frame) -> Void, onError: @escaping (String) -> Void) {
        self.onFrame = onFrame
        self.onError = onError
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else {
            onError("VTCompressionSessionCreate failed (\(status))")
            return nil
        }
        self.session = session
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)   // no B-frames: decode order = display order
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: 60))
        // Key frames are ~10x a normal frame. Lost packets are resent, and the TV asks for a key
        // frame when it needs one, so a periodic one is only a backstop.
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 10))
        setBitrate(bitrate)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit {
        if let session {
            VTCompressionSessionInvalidate(session)
        }
    }

    /// Can be called while encoding (step 3: adapt to the network).
    func setBitrate(_ bitrate: Int) {
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
        // Cap short bursts at 1.5x the average (bytes per 1 s window), so key frames don't flood Wi-Fi.
        set(kVTCompressionPropertyKey_DataRateLimits, [bitrate * 3 / 16, 1] as CFArray)
    }

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, forceKeyFrame: Bool = false) {
        guard let session else { return }
        let properties: CFDictionary? = forceKeyFrame
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
            : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            guard status == noErr, let sampleBuffer else {
                return self.onError("encode callback failed (\(status))")
            }
            if let frame = Self.annexB(sampleBuffer) { self.onFrame(frame) }
        }
        if status != noErr { onError("VTCompressionSessionEncodeFrame failed (\(status))") }
    }

    func invalidate() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
    }

    private func set(_ key: CFString, _ value: CFTypeRef) {
        guard let session else { return }
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr { onError("can't set \(key) (\(status))") }
    }

    // MARK: - AVCC (length-prefixed) → Annex B (start codes)

    private static func annexB(_ sampleBuffer: CMSampleBuffer) -> Frame? {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer),
              let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let isKeyFrame = !notSync

        var parameterSetCount = 0
        var nalLengthSize: Int32 = 4
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &parameterSetCount, nalUnitHeaderLengthOut: &nalLengthSize)

        var output = Data()
        if isKeyFrame {
            for index in 0..<parameterSetCount {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                    let pointer else { continue }
                output.append(contentsOf: startCode)
                output.append(pointer, count: size)
            }
        }

        let length = CMBlockBufferGetDataLength(block)
        var avcc = [UInt8](repeating: 0, count: length)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &avcc) == noErr else { return nil }

        let lengthSize = Int(nalLengthSize)
        var offset = 0
        while offset + lengthSize <= length {
            var nalLength = 0
            for i in 0..<lengthSize { nalLength = (nalLength << 8) | Int(avcc[offset + i]) }
            offset += lengthSize
            guard nalLength > 0, offset + nalLength <= length else { break }
            output.append(contentsOf: startCode)
            output.append(contentsOf: avcc[offset..<(offset + nalLength)])
            offset += nalLength
        }

        return Frame(data: output, isKeyFrame: isKeyFrame, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}
