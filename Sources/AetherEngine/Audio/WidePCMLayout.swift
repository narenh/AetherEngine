import AudioToolbox
import AetherLibavcodec
import AetherLibavutil

/// A linear PCM source wider than 7.1 whose speakers are named (7.1.4, 9.1.6 and the like). The bridge
/// (as 24-bit PCM) and the software decode (as float) carry it at its full width in its own speakers,
/// instead of playing it as stereo.
///
/// Such a track is what a server writes when it renders TrueHD Atmos or DTS:X to a speaker bed itself and
/// serves the bed in place of the object track. It needs none of the object-audio traits: the engine only
/// relabels and repacks it. 12 and 16 channels of PCM reach an HDMI receiver as Dolby Atmos with every
/// channel on its own speaker (measured for the engine's own rendered bed, see `SpatialBedFormat`).
///
/// | Accepted | |
/// |---|---|
/// | codec | linear PCM: `pcm_s16le/be`, `pcm_s24le/be`, `pcm_s32le/be`, `pcm_f32le/be`, `pcm_f64le/be` |
/// | channels | 9 to `maxChannels` |
/// | layout | native or custom order, every channel distinct, named by movenc's `chnl` box and by CoreAudio (`coreAudioLabel`) |
///
/// Anything else above 8 channels plays as stereo, as before, with the reason in the log. The common
/// refusal is an unspecified order: Matroska stores only a channel count for PCM, so a 12-channel
/// `A_PCM` track arrives without speaker names. MP4 or MOV with a `chnl` box carries them.
enum WidePCMLayout {

    /// The widest layout carried: 9.1.6, the widest bed measured on a device.
    static let maxChannels: Int32 = 16

    /// The PCM codecs whose samples are the speakers' samples, nothing companded or framed.
    static let linearPCMCodecs: [AVCodecID] = [
        AV_CODEC_ID_PCM_S16LE, AV_CODEC_ID_PCM_S16BE, AV_CODEC_ID_PCM_S24LE, AV_CODEC_ID_PCM_S24BE,
        AV_CODEC_ID_PCM_S32LE, AV_CODEC_ID_PCM_S32BE, AV_CODEC_ID_PCM_F32LE, AV_CODEC_ID_PCM_F32BE,
        AV_CODEC_ID_PCM_F64LE, AV_CODEC_ID_PCM_F64BE,
    ]

    enum Verdict: Equatable {
        /// 8 channels or fewer: not this type's business, every existing rule applies unchanged.
        case notWide
        /// Carried at full width.
        case carried
        /// Above 8 channels and not carried; the reason is the log line's.
        case refused(String)
    }

    static func verdict(codecID: AVCodecID, layout: UnsafePointer<AVChannelLayout>) -> Verdict {
        let count = layout.pointee.nb_channels
        guard count > 8 else { return .notWide }
        let name = avcodec_get_name(codecID).map { String(cString: $0) } ?? "codec \(codecID.rawValue)"
        guard linearPCMCodecs.contains(codecID) else {
            return .refused("\(name) is not linear PCM")
        }
        guard count <= maxChannels else {
            return .refused("\(count) channels, more than the \(maxChannels) carried")
        }
        guard layout.pointee.order == AV_CHANNEL_ORDER_NATIVE || layout.pointee.order == AV_CHANNEL_ORDER_CUSTOM else {
            return .refused("the container names no speakers (channel order \(layout.pointee.order.rawValue); "
                            + "Matroska PCM never does, MP4 or MOV with a chnl box does)")
        }
        var seen: [AVChannel] = []
        for i in 0..<count {
            let channel = av_channel_layout_channel_from_index(layout, UInt32(i))
            guard FLACChannelLabels.chnlPositions.contains(channel), coreAudioLabel(channel) != nil else {
                return .refused("channel \(i) (\(describe(channel))) has no position a chnl box and CoreAudio both name")
            }
            guard !seen.contains(channel) else {
                return .refused("channel \(i) (\(describe(channel))) appears twice")
            }
            seen.append(channel)
        }
        return .carried
    }

    static func carries(codecID: AVCodecID, layout: UnsafePointer<AVChannelLayout>) -> Bool {
        verdict(codecID: codecID, layout: layout) == .carried
    }

    /// Whether a PCM decode of this track keeps more than 8 channels: carried, and no `AudioShaping`
    /// cap or binaural render takes it to 8 or fewer.
    static func decodesWide(_ codecpar: UnsafeMutablePointer<AVCodecParameters>, shaping: AudioShaping) -> Bool {
        let count = codecpar.pointee.ch_layout.nb_channels
        guard carries(codecID: codecpar.pointee.codec_id, layout: &codecpar.pointee.ch_layout) else { return false }
        let shaped = shaping.isActive(forSourceChannels: count) ? shaping.outputChannels(forSource: count) : count
        return shaped > 8
    }

    /// The bed a carried layout is exactly, speaker for speaker, if it is one: its PCM then leaves in
    /// CoreAudio's order for that bed's `kAudioChannelLayoutTag_Atmos_*` tag, the very format the engine's
    /// rendered bed has been measured in, rather than in a channel-description layout no device has
    /// been measured with. FFmpeg's own `7.1.4` is the bed in another order. Its `9.1.6` is not: it names
    /// the extra front pair FLC/FRC, CoreAudio's Lc/Rc, where the Atmos bed has wides (WL/WR).
    static func matchingBed(_ layout: UnsafePointer<AVChannelLayout>) -> SpatialSpeakerLayout? {
        let count = Int(layout.pointee.nb_channels)
        let channels = Set((0..<count).map { av_channel_layout_channel_from_index(layout, UInt32($0)).rawValue })
        guard channels.count == count else { return nil }
        return SpatialSpeakerLayout.allCases.first { bed in
            bed.channelCount == count && Set(bed.speakers.map(\.avChannel.rawValue)) == channels
        }
    }

    /// The layout a carried source leaves in: the matching bed's order, else the source's own.
    static func outputLayout(for source: UnsafePointer<AVChannelLayout>, into layout: inout AVChannelLayout) {
        av_channel_layout_uninit(&layout)
        guard let bed = matchingBed(source) else {
            av_channel_layout_copy(&layout, source)
            return
        }
        guard av_channel_layout_custom_init(&layout, Int32(bed.channelCount)) >= 0 else {
            av_channel_layout_copy(&layout, source)
            return
        }
        for (i, speaker) in bed.speakers.enumerated() { layout.u.map[i].id = speaker.avChannel }
    }

    /// CoreAudio's description of a layout `outputLayout` produced, for a sample buffer: the bed's tag
    /// when it is one, else one label per channel. Nil when a channel has no CoreAudio label, which a
    /// carried layout never has.
    static func coreAudioLayout(for layout: UnsafePointer<AVChannelLayout>) -> (tag: AudioChannelLayoutTag, labels: [AudioChannelLabel])? {
        if let bed = matchingBed(layout), channelsInOrder(layout) == bed.speakers.map(\.avChannel) {
            return (bed.channelLayoutTag, [])
        }
        var labels: [AudioChannelLabel] = []
        for channel in channelsInOrder(layout) {
            guard let label = coreAudioLabel(channel) else { return nil }
            labels.append(label)
        }
        return (kAudioChannelLayoutTag_UseChannelDescriptions, labels)
    }

    /// Whether two layouts name the same speakers, in any order.
    static func sameSpeakers(_ a: UnsafePointer<AVChannelLayout>, _ b: UnsafePointer<AVChannelLayout>) -> Bool {
        guard a.pointee.nb_channels == b.pointee.nb_channels,
              a.pointee.order != AV_CHANNEL_ORDER_UNSPEC, b.pointee.order != AV_CHANNEL_ORDER_UNSPEC else { return false }
        return Set(channelsInOrder(a).map(\.rawValue)) == Set(channelsInOrder(b).map(\.rawValue))
    }

    static func channelsInOrder(_ layout: UnsafePointer<AVChannelLayout>) -> [AVChannel] {
        (0..<Int(layout.pointee.nb_channels)).map { av_channel_layout_channel_from_index(layout, UInt32($0)) }
    }

    /// The label AVFoundation reads back from movenc's `chnl` box for each position (measured on
    /// macOS 27), so the software decode labels a channel as the AVPlayer route does.
    static func coreAudioLabel(_ channel: AVChannel) -> AudioChannelLabel? {
        switch channel {
        case AV_CHAN_FRONT_LEFT: return kAudioChannelLabel_Left
        case AV_CHAN_FRONT_RIGHT: return kAudioChannelLabel_Right
        case AV_CHAN_FRONT_CENTER: return kAudioChannelLabel_Center
        case AV_CHAN_LOW_FREQUENCY: return kAudioChannelLabel_LFEScreen
        case AV_CHAN_LOW_FREQUENCY_2: return kAudioChannelLabel_LFE2
        case AV_CHAN_SIDE_LEFT: return kAudioChannelLabel_LeftSurround
        case AV_CHAN_SIDE_RIGHT: return kAudioChannelLabel_RightSurround
        case AV_CHAN_BACK_LEFT: return kAudioChannelLabel_RearSurroundLeft
        case AV_CHAN_BACK_RIGHT: return kAudioChannelLabel_RearSurroundRight
        case AV_CHAN_BACK_CENTER: return kAudioChannelLabel_CenterSurround
        case AV_CHAN_FRONT_LEFT_OF_CENTER: return kAudioChannelLabel_LeftCenter
        case AV_CHAN_FRONT_RIGHT_OF_CENTER: return kAudioChannelLabel_RightCenter
        case AV_CHAN_WIDE_LEFT: return kAudioChannelLabel_LeftWide
        case AV_CHAN_WIDE_RIGHT: return kAudioChannelLabel_RightWide
        case AV_CHAN_SURROUND_DIRECT_LEFT: return kAudioChannelLabel_LeftSurroundDirect
        case AV_CHAN_SURROUND_DIRECT_RIGHT: return kAudioChannelLabel_RightSurroundDirect
        case AV_CHAN_TOP_FRONT_LEFT: return kAudioChannelLabel_VerticalHeightLeft
        case AV_CHAN_TOP_FRONT_RIGHT: return kAudioChannelLabel_VerticalHeightRight
        case AV_CHAN_TOP_FRONT_CENTER: return kAudioChannelLabel_VerticalHeightCenter
        case AV_CHAN_TOP_SIDE_LEFT: return kAudioChannelLabel_LeftTopMiddle
        case AV_CHAN_TOP_SIDE_RIGHT: return kAudioChannelLabel_RightTopMiddle
        case AV_CHAN_TOP_BACK_LEFT: return kAudioChannelLabel_LeftTopRear
        case AV_CHAN_TOP_BACK_RIGHT: return kAudioChannelLabel_RightTopRear
        case AV_CHAN_TOP_BACK_CENTER: return kAudioChannelLabel_CenterTopRear
        case AV_CHAN_TOP_CENTER: return kAudioChannelLabel_TopCenterSurround
        default: return nil
        }
    }

    private static func describe(_ channel: AVChannel) -> String {
        var buf = [CChar](repeating: 0, count: 32)
        guard av_channel_name(&buf, buf.count, channel) >= 0 else { return "\(channel.rawValue)" }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
