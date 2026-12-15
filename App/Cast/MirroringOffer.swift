import Foundation

/// Cast Streaming OFFER messages for the Chromecast's built-in mirroring receiver.
/// Field names and payload types follow Chromium's Open Screen implementation
/// (cast/streaming/offer_messages.cc, rtp_defines.h); the protocol has no public spec.
struct MirroringOffer {
    struct Stream {
        let name: String
        let fields: [String: Any]
    }

    /// What the sender needs to know about a stream it offered: how to address and encrypt it.
    struct Keys {
        let ssrc: UInt32
        let payloadType: UInt8
        let aesKey: [UInt8]       // 16 bytes
        let aesIvMask: [UInt8]    // 16 bytes

        static func random(ssrc: ClosedRange<UInt32>, payloadType: UInt8) -> Keys {
            Keys(ssrc: .random(in: ssrc), payloadType: payloadType,
                 aesKey: MirroringOffer.randomBytes(16), aesIvMask: MirroringOffer.randomBytes(16))
        }
    }

    let name: String
    let streams: [Stream]

    /// For the probe button: tried in order until one is accepted. The first is what Beam
    /// uses; the last is what Chrome sends by default, as a control for "is our OFFER valid at all".
    static let variants: [MirroringOffer] = [
        MirroringOffer(name: "H.264 + AAC", streams: [aac(index: 0), h264(index: 1)]),
        MirroringOffer(name: "H.264 + Opus", streams: [opus(index: 0), h264(index: 1)]),
        MirroringOffer(name: "VP8 + Opus (Chrome default)", streams: [opus(index: 0), vp8(index: 1)]),
    ]

    /// Payload types from Open Screen's RtpPayloadType enum.
    static let h264PayloadType: UInt8 = 101
    static let aacPayloadType: UInt8 = 97

    static func randomVideoKeys() -> Keys { Keys.random(ssrc: 500_001...1_000_000, payloadType: h264PayloadType) }
    static func randomAudioKeys() -> Keys { Keys.random(ssrc: 1...500_000, payloadType: aacPayloadType) }

    /// Low-latency mirroring: H.264 video, plus AAC audio if `audio` is given.
    /// Audio (when present) is stream index 0 and video index 1, as in the probe's accepted OFFER.
    static func lowLatency(video videoKeys: Keys, audio audioKeys: Keys?, maxBitRate: Int, audioBitRate: Int,
                           targetDelayMs: Int) -> MirroringOffer {
        var streams: [Stream] = []
        if let audioKeys {
            var fields = common(index: 0, type: "audio_source", codec: "aac", keys: audioKeys, timeBase: "1/48000")
            fields["bitRate"] = audioBitRate
            fields["sampleRate"] = 48_000
            fields["channels"] = 2
            fields["targetDelay"] = targetDelayMs
            streams.append(Stream(name: "AAC", fields: fields))
        }
        var fields = video(index: streams.count, codec: "h264", keys: videoKeys)
        fields["maxBitRate"] = maxBitRate
        fields["targetDelay"] = targetDelayMs
        fields["maxFrameRate"] = "60"
        streams.append(Stream(name: "H.264", fields: fields))
        return MirroringOffer(name: streams.map(\.name).joined(separator: " + "), streams: streams)
    }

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

    private static func common(index: Int, type: String, codec: String, keys: Keys, timeBase: String) -> [String: Any] {
        [
            "index": index,
            "type": type,
            "codecName": codec,
            "rtpProfile": "cast",
            "rtpPayloadType": Int(keys.payloadType),
            "ssrc": keys.ssrc,
            "targetDelay": 400,                 // ms of receiver buffering
            "aesKey": hex(keys.aesKey),         // frames are AES-128-CTR encrypted
            "aesIvMask": hex(keys.aesIvMask),
            "receiverRtcpEventLog": false,
            "timeBase": timeBase,
        ]
    }

    private static func audio(index: Int, codec: String, payloadType: UInt8) -> [String: Any] {
        let keys = Keys.random(ssrc: 1...500_000, payloadType: payloadType)
        var fields = common(index: index, type: "audio_source", codec: codec, keys: keys, timeBase: "1/48000")
        fields["bitRate"] = 128_000
        fields["sampleRate"] = 48_000
        fields["channels"] = 2
        return fields
    }

    private static func video(index: Int, codec: String, keys: Keys) -> [String: Any] {
        var fields = common(index: index, type: "video_source", codec: codec, keys: keys, timeBase: "1/90000")
        fields["maxFrameRate"] = "30"
        fields["maxBitRate"] = 6_000_000
        fields["resolutions"] = [["width": 1920, "height": 1080]]
        return fields
    }

    private static func videoKeys(_ payloadType: UInt8) -> Keys {
        Keys.random(ssrc: 500_001...1_000_000, payloadType: payloadType)
    }

    private static func opus(index: Int) -> Stream { Stream(name: "Opus", fields: audio(index: index, codec: "opus", payloadType: 96)) }
    private static func aac(index: Int) -> Stream { Stream(name: "AAC", fields: audio(index: index, codec: "aac", payloadType: 97)) }
    private static func vp8(index: Int) -> Stream { Stream(name: "VP8", fields: video(index: index, codec: "vp8", keys: videoKeys(100))) }
    private static func h264(index: Int) -> Stream { Stream(name: "H.264", fields: video(index: index, codec: "h264", keys: videoKeys(h264PayloadType))) }

    fileprivate static func randomBytes(_ count: Int) -> [UInt8] {
        (0..<count).map { _ in UInt8.random(in: .min ... .max) }
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
