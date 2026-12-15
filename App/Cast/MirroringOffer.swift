import Foundation

/// Cast Streaming OFFER messages for the Chromecast's built-in mirroring receiver.
/// Field names and payload types follow Chromium's Open Screen implementation
/// (cast/streaming/offer_messages.cc, rtp_defines.h); the protocol has no public spec.
struct MirroringOffer {
    struct Stream {
        let name: String
        let fields: [String: Any]
    }

    let name: String
    let streams: [Stream]

    /// Tried in order until one is accepted. The first is what Beam would use;
    /// the last is what Chrome sends by default, as a control for "is our OFFER valid at all".
    static let variants: [MirroringOffer] = [
        MirroringOffer(name: "H.264 + AAC", streams: [aac(index: 0), h264(index: 1)]),
        MirroringOffer(name: "H.264 + Opus", streams: [opus(index: 0), h264(index: 1)]),
        MirroringOffer(name: "VP8 + Opus (Chrome default)", streams: [opus(index: 0), vp8(index: 1)]),
    ]

    func message(seqNum: Int) -> [String: Any] {
        [
            "type": "OFFER",
            "seqNum": seqNum,
            "offer": [
                "castMode": "mirroring",
                "supportedStreams": streams.map(\.fields),
            ] as [String: Any],
        ]
    }

    // MARK: - Streams

    private static func common(index: Int, type: String, codec: String, payloadType: Int,
                               ssrc: UInt32, timeBase: String) -> [String: Any] {
        [
            "index": index,
            "type": type,
            "codecName": codec,
            "rtpProfile": "cast",
            "rtpPayloadType": payloadType,
            "ssrc": ssrc,
            "targetDelay": 400,                 // ms of receiver buffering
            "aesKey": randomHex(16),            // frames are AES-128 encrypted
            "aesIvMask": randomHex(16),
            "receiverRtcpEventLog": false,
            "timeBase": timeBase,
        ]
    }

    private static func audio(index: Int, codec: String, payloadType: Int) -> [String: Any] {
        var fields = common(index: index, type: "audio_source", codec: codec, payloadType: payloadType,
                            ssrc: .random(in: 1...500_000), timeBase: "1/48000")
        fields["bitRate"] = 128_000
        fields["sampleRate"] = 48_000
        fields["channels"] = 2
        return fields
    }

    private static func video(index: Int, codec: String, payloadType: Int) -> [String: Any] {
        var fields = common(index: index, type: "video_source", codec: codec, payloadType: payloadType,
                            ssrc: .random(in: 500_001...1_000_000), timeBase: "1/90000")
        fields["maxFrameRate"] = "30"
        fields["maxBitRate"] = 6_000_000
        fields["resolutions"] = [["width": 1920, "height": 1080]]
        return fields
    }

    // Payload types from Open Screen's RtpPayloadType enum.
    private static func opus(index: Int) -> Stream { Stream(name: "Opus", fields: audio(index: index, codec: "opus", payloadType: 96)) }
    private static func aac(index: Int) -> Stream { Stream(name: "AAC", fields: audio(index: index, codec: "aac", payloadType: 97)) }
    private static func vp8(index: Int) -> Stream { Stream(name: "VP8", fields: video(index: index, codec: "vp8", payloadType: 100)) }
    private static func h264(index: Int) -> Stream { Stream(name: "H.264", fields: video(index: index, codec: "h264", payloadType: 101)) }

    private static func randomHex(_ count: Int) -> String {
        (0..<count).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }
}
