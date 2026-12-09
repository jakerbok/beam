import CoreVideo
import ImageIO
import VideoToolbox

/// Turns a raw ReplayKit screen frame into an upright 1920x1080 frame:
/// landscape content (phone turned sideways) is rotated to fill the TV,
/// portrait content is centred with black bars. Uses the hardware scaler/rotator.
final class FrameProcessor {
    static let width = 1920
    static let height = 1080

    private enum Rotation { case clockwise, counterClockwise }

    private var transfer: VTPixelTransferSession?
    private var rotation: VTPixelRotationSession?
    private var currentRotation: Rotation?
    private let outputPool = FrameProcessor.makePool(width: FrameProcessor.width, height: FrameProcessor.height)
    private let sidewaysPool = FrameProcessor.makePool(width: FrameProcessor.height, height: FrameProcessor.width)   // 1080x1920

    init() {
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        if let transfer {
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
        }
        VTPixelRotationSessionCreate(allocator: nil, pixelRotationSessionOut: &rotation)
    }

    func process(_ source: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> CVPixelBuffer? {
        guard let transfer, let output = Self.makeBuffer(outputPool) else { return nil }

        switch orientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            // Scale first (to 1080x1920, still sideways), then rotate into 1920x1080.
            guard let rotation, let sideways = Self.makeBuffer(sidewaysPool),
                  VTPixelTransferSessionTransferImage(transfer, from: source, to: sideways) == noErr else { return nil }
            let wanted: Rotation = (orientation == .right || orientation == .rightMirrored) ? .clockwise : .counterClockwise
            if wanted != currentRotation {
                let value = wanted == .clockwise ? kVTRotation_CW90 : kVTRotation_CCW90
                VTSessionSetProperty(rotation, key: kVTPixelRotationPropertyKey_Rotation, value: value)
                currentRotation = wanted
            }
            guard VTPixelRotationSessionRotateImage(rotation, from: sideways, to: output) == noErr else { return nil }
            return output
        default:
            guard VTPixelTransferSessionTransferImage(transfer, from: source, to: output) == noErr else { return nil }
            return output
        }
    }

    private static func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        return pool
    }

    private static func makeBuffer(_ pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}
