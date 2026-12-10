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
    /// ~20 s of video. A short window means a player that has fallen a few seconds
    /// behind (after Wi-Fi hiccups) asks for segments that are already gone.
    /// At 4 Mbps this is ~10 MB, well inside the extension's memory limit.
    private let keep = 20
    /// Must stay constant for the whole stream (HLS spec). Segments are ~1 s.
    private let targetDuration = 2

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

    /// Oldest and newest sequence numbers currently held (for logging misses).
    func range() -> ClosedRange<Int>? {
        locked {
            guard let first = segments.first, let last = segments.last else { return nil }
            return first.sequence...last.sequence
        }
    }

    func playlist() -> String? {
        locked {
            guard initSegment != nil, let first = segments.first else { return nil }
            var lines = [
                "#EXTM3U",
                "#EXT-X-VERSION:7",
                "#EXT-X-TARGETDURATION:\(targetDuration)",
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
