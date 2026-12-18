import Foundation
import AVFoundation
import FFmpegHeaders
import FFmpegCBridge

final class AudioRenderer {

    var engine: AVAudioEngine?
    var player: AVAudioPlayerNode?
    private var varispeedNode: AVAudioUnitTimePitch?
    private(set) var playbackRate: Double = 1.0

    func setPlaybackRate(_ rate: Double) {
        playbackRate = rate
        varispeedNode?.rate = Float(rate)
    }

    func render(frame: UnsafeMutablePointer<AVFrame>,
                codec: UnsafeMutablePointer<AVCodecContext>,
                log: (String) -> Void) {

        let sampleFmt = codec.pointee.sample_fmt
        let nbSamples = Int(frame.pointee.nb_samples)
        let nbChannels = Int(codec.pointee.ch_layout.nb_channels)
        let sampleRate = Double(frame.pointee.sample_rate)

        guard nbSamples > 0, nbChannels > 0 else { return }

        let channelLayout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Stereo)!
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                   sampleRate: sampleRate,
                                   interleaved: false,
                                   channelLayout: channelLayout)

        if engine == nil || engine?.isRunning != true {
            let eng = AVAudioEngine()
            let pNode = AVAudioPlayerNode()
            pNode.volume = 1.0
            let vsNode = AVAudioUnitTimePitch()
            vsNode.rate = Float(playbackRate)
            vsNode.pitch = 0
            engine = eng
            player = pNode
            varispeedNode = vsNode
            eng.attach(pNode)
            eng.attach(vsNode)
            eng.connect(pNode, to: vsNode, format: format)
            eng.connect(vsNode, to: eng.mainMixerNode, format: format)
            eng.prepare()
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                try AVAudioSession.sharedInstance().setActive(true)
                try eng.start()
            } catch {
                log("FFmpeg## AVAudioEngine start failed: \(error)")
                engine = nil
                player = nil
                return
            }
            pNode.play()
        } else if player?.isPlaying != true {
            player?.play()
        }

        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format,
                                               frameCapacity: AVAudioFrameCount(nbSamples))
        else { return }
        pcmBuffer.frameLength = AVAudioFrameCount(nbSamples)
        guard let outChannels = pcmBuffer.floatChannelData else { return }

        var srcPlanes = [UnsafeMutablePointer<UInt8>?](repeating: nil, count: 8)
        withUnsafeBytes(of: frame.pointee.data) { raw in
            let ptrs = raw.bindMemory(to: UnsafeMutablePointer<UInt8>?.self)
            for i in 0..<min(8, ptrs.count) { srcPlanes[i] = ptrs[i] }
        }

        let isPlanar = av_sample_fmt_is_planar(sampleFmt) != 0

        for outCh in 0..<2 {
            let srcCh = min(outCh, nbChannels - 1)
            let planeIdx = isPlanar ? srcCh : 0
            guard let plane = srcPlanes[planeIdx] else { continue }

            switch sampleFmt {
            case AV_SAMPLE_FMT_FLTP:
                plane.withMemoryRebound(to: Float.self, capacity: nbSamples) { src in
                    outChannels[outCh].update(from: src, count: nbSamples)
                }
            case AV_SAMPLE_FMT_S16P:
                plane.withMemoryRebound(to: Int16.self, capacity: nbSamples) { src in
                    for i in 0..<nbSamples { outChannels[outCh][i] = Float(src[i]) / 32768.0 }
                }
            case AV_SAMPLE_FMT_FLT:
                plane.withMemoryRebound(to: Float.self, capacity: nbSamples * nbChannels) { src in
                    for i in 0..<nbSamples { outChannels[outCh][i] = src[i * nbChannels + srcCh] }
                }
            case AV_SAMPLE_FMT_S16:
                plane.withMemoryRebound(to: Int16.self, capacity: nbSamples * nbChannels) { src in
                    for i in 0..<nbSamples { outChannels[outCh][i] = Float(src[i * nbChannels + srcCh]) / 32768.0 }
                }
            case AV_SAMPLE_FMT_S32P:
                plane.withMemoryRebound(to: Int32.self, capacity: nbSamples) { src in
                    for i in 0..<nbSamples { outChannels[outCh][i] = Float(src[i]) / 2147483648.0 }
                }
            case AV_SAMPLE_FMT_S32:
                plane.withMemoryRebound(to: Int32.self, capacity: nbSamples * nbChannels) { src in
                    for i in 0..<nbSamples { outChannels[outCh][i] = Float(src[i * nbChannels + srcCh]) / 2147483648.0 }
                }
            default:
                log("FFmpeg## Unsupported audio sample format: \(sampleFmt.rawValue)")
                return
            }
        }

        player?.scheduleBuffer(pcmBuffer, completionHandler: nil)
    }

    func freeResources() {
        if engine?.isRunning == true { engine?.stop() }
        if player?.isPlaying == true { player?.stop() }
        varispeedNode = nil
    }
}
