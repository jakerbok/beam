import OSLog
import ReplayKit

/// Runs in a separate process while the screen broadcast is active.
/// Milestone 1: just receive frames. Later: encode + stream to the Chromecast.
final class SampleHandler: RPBroadcastSampleHandler {
    private let log = Logger(subsystem: "com.beamcast", category: "broadcast")
    private var videoFrames = 0
    private var audioBuffers = 0

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        log.info("Broadcast started")
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .video: videoFrames += 1
        case .audioApp: audioBuffers += 1
        case .audioMic: break
        @unknown default: break
        }
    }

    override func broadcastFinished() {
        log.info("Broadcast finished: \(self.videoFrames) video frames, \(self.audioBuffers) audio buffers")
    }
}
