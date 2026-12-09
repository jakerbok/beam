import Foundation

/// Thread-safe in-memory store of the live HLS stream: one init segment plus
/// the most recent media segments. Keeps memory small (extension limit ~50 MB).
final class SegmentStore {
    private struct Segment {
        let sequence: Int
        let duration: Double
        let data: Data
    }

    private let lock = NSLock()
    private var initSegment: Data?
    private var segments: [Segment] = []
    private var nextSequence = 0
    private let keep = 6

    /// Called (on an arbitrary queue) with the total number of segments produced so far.
    var onSegment: ((Int) -> Void)?

    func setInitSegment(_ data: Data) {
        locked { initSegment = data }
    }

    func addSegment(_ data: Data, duration: Double) {
        let produced: Int = locked {
            segments.append(Segment(sequence: nextSequence, duration: duration, data: data))
            nextSequence += 1
            if segments.count > keep { segments.removeFirst(segments.count - keep) }
            return nextSequence
        }
        onSegment?(produced)
    }

    func initData() -> Data? { locked { initSegment } }

    func segment(_ sequence: Int) -> Data? {
        locked { segments.first { $0.sequence == sequence }?.data }
    }

    func playlist() -> String? {
        locked {
            guard initSegment != nil, let first = segments.first else { return nil }
            let target = max(1, Int(segments.map(\.duration).max()!.rounded(.up)))
            var lines = [
                "#EXTM3U",
                "#EXT-X-VERSION:7",
                "#EXT-X-TARGETDURATION:\(target)",
                "#EXT-X-MEDIA-SEQUENCE:\(first.sequence)",
                "#EXT-X-INDEPENDENT-SEGMENTS",
                "#EXT-X-MAP:URI=\"init.mp4\"",
            ]
            for segment in segments {
                lines.append(String(format: "#EXTINF:%.3f,", segment.duration))
                lines.append("seg\(segment.sequence).m4s")
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
