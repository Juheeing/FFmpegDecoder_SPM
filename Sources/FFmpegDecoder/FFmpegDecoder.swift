import Foundation
import AVFoundation
import CoreImage
import CoreGraphics
import FFmpegHeaders
import FFmpegCBridge

// MARK: - Public Types

@objc public enum PlayerState: Int {
    case initialized    = 0
    case preparing      = 1
    case readyToPlay    = 2
    case buffering      = 3
    case bufferFinished = 4
    case paused         = 5
    case playedToTheEnd = 6
    case error          = 7
    case stop           = 8
}

@objc public protocol DecoderDelegate: AnyObject {
    func receivedDecodedCIImage(_ ciImage: CIImage)
    func receivedCurrentTime(_ currentTime: Int64, duration: Int64)
    func receivedState(_ state: PlayerState)
    func receivedSeekingState(_ success: Bool)
    func receivedVideoSize(_ videoSize: CGSize)
}

// MARK: - FFmpegDecoder

@objc public final class FFmpegDecoder: NSObject {

    private static let version = "1.1.1"

    @objc public weak var delegate: (any DecoderDelegate)?
    @objc public var engine: AVAudioEngine?
    @objc public var player: AVAudioPlayerNode?
    /// 영상 회전 각도. 0(기본값), 90, 270만 유효.
    @objc public var rotationDegrees: Int = 0
    /// true면 디코딩된 프레임을 센터 크롭하여 항상 16:9 비율로 전달.
    @objc public var forceAspectRatio16by9: Bool = true
    
    private var varispeedNode: AVAudioUnitTimePitch?
    private var playbackRate: Double = 1.0

    // FFmpeg C context pointers
    private var swsCtx: OpaquePointer?
    private var pFormatContext: UnsafeMutablePointer<AVFormatContext>?
    private var pVCtx: UnsafeMutablePointer<AVCodecContext>?
    private var pACtx: UnsafeMutablePointer<AVCodecContext>?
    private var pVStream: UnsafeMutablePointer<AVStream>?
    private var pAStream: UnsafeMutablePointer<AVStream>?
    private var packet: UnsafeMutablePointer<AVPacket>?
    private var vFrame: UnsafeMutablePointer<AVFrame>?
    private var aFrame: UnsafeMutablePointer<AVFrame>?
    private var outputFrameSize: CGSize = .zero

    // Pixel format buffers
    private var dst_data = [UnsafeMutablePointer<UInt8>?](repeating: nil, count: 4)
    private var dst_linesize = [Int32](repeating: 0, count: 4)

    private var vidx: Int32 = -1
    private var aidx: Int32 = -1

    // Per-instance interrupt flag — heap-allocated so its address stays stable across calls
    // and is not shared between decoder instances (unlike a file-level global).
    private let stoppedFlag = UnsafeMutablePointer<CBool>.allocate(capacity: 1)

    // Playback state
    private var decodingStopped = false
    private var isPaused = false
    private var isPlayingInternal = true
    private var isSeeking = false
    private var seekTarget: Double = 0
    private var hasPendingSeek = false
    private var hasEverSeeked = false
    private var pendingSeekSeconds: Double = 0
    private var needLog = false
    private var needInterrupt = false
    private let queueCondition = NSCondition()
    private var packetQueue: [UnsafeMutablePointer<AVPacket>] = []
    private let readQueue = DispatchQueue(label: "com.ffmpeg.readqueue")
    private let readContextLock = NSLock()
    private var eofReached = false
    private var usePacketQueue = false
    private var firstAudioFrameSeen = false
    private var decodingStartWallTime: Double = 0
    private var decodingStartPTS: Double = 0
    private var lastRescaledPTS: Int64 = -1
    private var lastRescaledAudioPTS: Int64 = -1
    private var ptsOffset: Int64 = 0
    private var currentState: Int = 0

    // PTS-based frame timing for non-RTSP sources (file://, http://)
    private var sourceURL: String = ""
    private var streamOptions: [String: String] = [:]
    private var forceReadThreadRestart: Bool = false
    // readThread가 packetQueue 꽉 차서 blocked된 시점 (CFAbsoluteTimeGetCurrent)
    // seek 직전에 capturedQueueFullSince에 복사해 세션 사망 여부 판단에 사용
    private var queueFullSince: TimeInterval = 0
    private var capturedQueueFullSince: TimeInterval = 0
    // seek 직전 eofReached 상태 — 서버 BYE/EOF로 세션이 이미 종료됐는지 판단
    private var capturedEOF: Bool = false
    private var frameStartWallTime: Double = 0
    private var frameStartPTS: Double = -1

    // RTSP PAUSE/PLAY 중복 전송 방지
    private var rtspPaused = false

    private let decodingQueue = DispatchQueue.global(qos: .default)
    private let decodingGroup = DispatchGroup()

    @objc public override init() {
        stoppedFlag.initialize(to: false)
        super.init()
    }

    deinit {
        stopDecoding()
        // stoppedFlag must outlive the decoding loop's interrupt callback.
        // notify fires asynchronously after the decoding loop (and clearResources) finishes,
        // avoiding both the original race condition and the serial-queue deadlock.
        let flag = stoppedFlag
        decodingGroup.notify(queue: .global()) {
            flag.deallocate()
        }
    }

    // MARK: - Public API

    @objc public func startStreaming(_ url: String,
                                     withOptions options: [String: String],
                                     needLog: Bool,
                                     needInterrupt: Bool) {
        startStreaming(url, withOptions: options, needLog: needLog,
                       needInterrupt: needInterrupt, usePacketQueue: false)
    }

    @objc public func startStreaming(_ url: String,
                                     withOptions options: [String: String],
                                     needLog: Bool,
                                     needInterrupt: Bool,
                                     usePacketQueue: Bool) {
        stoppedFlag.pointee = false
        decodingStopped = false
        eofReached = false
        self.usePacketQueue = usePacketQueue
        self.needLog = needLog
        self.needInterrupt = needInterrupt
        sourceURL = url
        streamOptions = options
        frameStartPTS = -1
        frameStartWallTime = 0
        rtspPaused = false
        firstAudioFrameSeen = false
        decodingStartWallTime = 0
        decodingStartPTS = 0
        // 이전 세션의 seek 상태가 새 세션 시작 시 오작동하지 않도록 초기화.
        // 영상 끝 무렵 seek()가 호출된 뒤 startStreaming()이 실행되면
        // isSeeking=true가 남아 stale seekTarget으로 즉시 seek 시도하는 버그 방지.
        isSeeking = false
        seekTarget = 0
        hasPendingSeek = false
        hasEverSeeked = false
        pendingSeekSeconds = 0
        ptsOffset = 0
        lastRescaledPTS = -1
        lastRescaledAudioPTS = -1
        capturedQueueFullSince = 0
        capturedEOF = false
        queueFullSince = 0
        let group = decodingGroup
        group.enter()
        decodingQueue.async { [weak self, group] in
            self?.openFile(url, options: options)
            group.leave()
        }
    }

    @objc public func stopDecoding() {
        log("FFmpeg## stopDecoding")
        stoppedFlag.pointee = true
        queueCondition.lock()
        let shouldNotify = !decodingStopped && currentState != 0
        decodingStopped = true
        queueCondition.broadcast()
        queueCondition.unlock()
        if shouldNotify { sendState(.stop) }
    }

    @objc public func pause() {
        queueCondition.lock()
        isPaused = true
        queueCondition.unlock()
    }

    @objc public func resume() {
        queueCondition.lock()
        isPaused = false
        queueCondition.broadcast()
        queueCondition.unlock()
    }

    @objc public func seek(_ seconds: Double) {
        log("FFmpeg## isSeeking")
        queueCondition.lock()
        seekTarget = seconds
        isSeeking = true
        queueCondition.broadcast()
        queueCondition.unlock()
    }

    @objc public func isPlaying() -> Bool {
        return !isPaused
    }

    @objc public func setPlaybackRate(_ rate: Double) {
        varispeedNode?.rate = Float(rate)
        decodingQueue.async { [weak self] in
            self?.playbackRate = rate
            self?.frameStartPTS = -1       // decodingOriginal용 throttleVideo baseline 리셋
            self?.firstAudioFrameSeen = false  // decodingWithQueue A/V sync baseline 리셋
            self?.lastRescaledAudioPTS = -1
        }
    }

    // MARK: - Logging

    @objc public func log(_ text: String) {
        NSLog("%@", text)
        guard needLog else { return }

        let now = Date()
        let fileFormatter = DateFormatter()
        fileFormatter.dateFormat = "yyyy-MM-dd_HH"
        let fileName = fileFormatter.string(from: now) + ".txt"

        let fileManager = FileManager.default
        guard let docsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let fileURL = docsURL.appendingPathComponent(fileName)

        let tsFormatter = DateFormatter()
        tsFormatter.dateFormat = "HH:mm:ss"
        let logLine = "[\(tsFormatter.string(from: now))] \(text)\n"
        guard let logData = logLine.data(using: .utf8) else { return }

        if fileManager.fileExists(atPath: fileURL.path) {
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile()
                handle.write(logData)
                handle.closeFile()
            }
        } else {
            try? logData.write(to: fileURL)
        }
    }

    // MARK: - Private: Open

    private func openFile(_ url: String, options: [String: String]) {
        log("FFmpeg## SPM Version: \(FFmpegDecoder.version)")
        log("FFmpeg## openFile: \(url)")

        if currentState != 0 { sendState(.stop) }
        ffmpeg_setup_log_callback()
        av_log_set_level(AV_LOG_DEBUG)
        avformat_network_init()

        pFormatContext = avformat_alloc_context()
        if needInterrupt {
            pFormatContext?.pointee.interrupt_callback.callback = ffmpeg_interrupt_check
            pFormatContext?.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(stoppedFlag)
        }

        var opts: OpaquePointer? = nil
        for (key, value) in options {
            key.withCString { keyPtr in
                value.withCString { valuePtr in
                    _ = av_dict_set(&opts, keyPtr, valuePtr, 0)
                }
            }
        }

        var ret = url.withCString { avformat_open_input(&pFormatContext, $0, nil, &opts) }

        if ret != 0 {
            log("FFmpeg## File Open Failed")
            stopDecoding()
            if currentState != 7 { sendState(.error) }
            return
        }

        let maxRetry = 3
        for i in 0..<maxRetry {
            ret = avformat_find_stream_info(pFormatContext, nil)

            var hasVideoParams = false
            if let ctx = pFormatContext {
                for s in 0..<Int(ctx.pointee.nb_streams) {
                    if let stream = ctx.pointee.streams[s],
                       let par = stream.pointee.codecpar,
                       par.pointee.codec_type == AVMEDIA_TYPE_VIDEO,
                       par.pointee.width > 0, par.pointee.height > 0 {
                        hasVideoParams = true
                        break
                    }
                }
            }

            if hasVideoParams {
                log("FFmpeg## Stream info found on attempt \(i + 1)")
                break
            }

            log("FFmpeg## Retrying find_stream_info (\(i + 1)/\(maxRetry))...")
            avformat_close_input(&pFormatContext)
            pFormatContext = avformat_alloc_context()
            pFormatContext?.pointee.interrupt_callback.callback = ffmpeg_interrupt_check
            pFormatContext?.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(stoppedFlag)

            ret = url.withCString { avformat_open_input(&pFormatContext, $0, nil, &opts) }
            if ret != 0 { break }
        }

        if ret < 0 {
            log("FFmpeg## Fail to get Stream Info")
            stopDecoding()
            return
        }

        openCodec()
    }

    private func openCodec() {
        vidx = av_find_best_stream(pFormatContext, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        aidx = av_find_best_stream(pFormatContext, AVMEDIA_TYPE_AUDIO, -1, vidx, nil, 0)

        if vidx >= 0 {
            pVStream = pFormatContext?.pointee.streams[Int(vidx)]
            guard let pVPara = pVStream?.pointee.codecpar else {
                if currentState != 7 { sendState(.error) }
                return
            }
            log("FFmpeg## 비디오 codec_id: \(pVPara.pointee.codec_id.rawValue) (\(String(cString: avcodec_get_name(pVPara.pointee.codec_id))))")

            guard let vCodec = avcodec_find_decoder(pVPara.pointee.codec_id) else {
                log("FFmpeg## 비디오 코덱을 찾을 수 없습니다. codec_id = \(pVPara.pointee.codec_id.rawValue)")
                if currentState != 7 { sendState(.error) }
                return
            }
            pVCtx = avcodec_alloc_context3(vCodec)
            avcodec_parameters_to_context(pVCtx, pVPara)
            var hwCtx: UnsafeMutablePointer<AVBufferRef>? = nil
            if av_hwdevice_ctx_create(&hwCtx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) == 0 {
                pVCtx?.pointee.hw_device_ctx = hwCtx
                log("FFmpeg## VideoToolbox hardware acceleration enabled")
            } else {
                log("FFmpeg## VideoToolbox not available, using software decoding")
            }
            avcodec_open2(pVCtx, vCodec, nil)
            log("FFmpeg## 비디오 코덱: \(vCodec.pointee.id.rawValue), \(String(cString: vCodec.pointee.name))")
        }

        if aidx >= 0 {
            pAStream = pFormatContext?.pointee.streams[Int(aidx)]
            guard let pAPara = pAStream?.pointee.codecpar else {
                if currentState != 7 { sendState(.error) }
                return
            }
            log("FFmpeg## 오디오 codec_id: \(pAPara.pointee.codec_id.rawValue) (\(String(cString: avcodec_get_name(pAPara.pointee.codec_id))))")

            guard let aCodec = avcodec_find_decoder(pAPara.pointee.codec_id) else {
                log("FFmpeg## 오디오 코덱을 찾을 수 없습니다. codec_id = \(pAPara.pointee.codec_id.rawValue)")
                if currentState != 7 { sendState(.error) }
                return
            }
            pACtx = avcodec_alloc_context3(aCodec)
            avcodec_parameters_to_context(pACtx, pAPara)
            avcodec_open2(pACtx, aCodec, nil)
            log("FFmpeg## 오디오 코덱: \(aCodec.pointee.id.rawValue), \(String(cString: aCodec.pointee.name))")
        }

        decoding()
    }

    // MARK: - Private: Decode loop

    private func decoding() {
        if usePacketQueue {
            decodingWithQueue()
        } else {
            decodingOriginal()
        }
    }

    // Read thread: pause 중에도 독립적으로 패킷 수신 지속 → decoder state 보존, IDR 불필요
    private func readThread() {
        while !decodingStopped && !forceReadThreadRestart {
            guard let pkt = av_packet_alloc() else { break }
            readContextLock.lock()
            let ret = av_read_frame(pFormatContext, pkt)
            readContextLock.unlock()

            if ret < 0 {
                var toFree: UnsafeMutablePointer<AVPacket>? = pkt
                av_packet_free(&toFree)
                if ret == kFFmpegErrorEOF {
                    log("FFmpeg## readThread EOF")
                    queueCondition.lock()
                    eofReached = true
                    queueCondition.signal()
                    // seek이 발생하면 eofReached = false + signal로 깨어나 새 위치에서 재개
                    // stopDecoding이면 decodingStopped = true → 루프 탈출
                    // forceReadThreadRestart이면 reconnect 중 → 루프 탈출
                    while eofReached && !decodingStopped && !forceReadThreadRestart {
                        queueCondition.wait()
                    }
                    queueCondition.unlock()
                    if !decodingStopped && !forceReadThreadRestart { continue }
                } else {
                    log("FFmpeg## readThread error: \(ret)")
                }
                break
            }

            queueCondition.lock()
            // 큐가 꽉 차면 decode thread가 소비할 때까지 대기 (최대 5000패킷 ≈ 60초 버퍼)
            if packetQueue.count >= 5000 && queueFullSince == 0 {
                queueFullSince = CFAbsoluteTimeGetCurrent()
            }
            while packetQueue.count >= 5000 && !decodingStopped && !forceReadThreadRestart {
                queueCondition.wait()
            }
            queueFullSince = 0  // 큐에 여유 생김 → 세션 추적 초기화
            if !decodingStopped && !forceReadThreadRestart {
                packetQueue.append(pkt)
                queueCondition.signal()
            } else {
                var toFree: UnsafeMutablePointer<AVPacket>? = pkt
                av_packet_free(&toFree)
            }
            queueCondition.unlock()
        }

        // decode thread가 대기 중일 수 있으므로 깨워서 종료 확인하게 함
        queueCondition.lock()
        queueCondition.broadcast()
        queueCondition.unlock()
    }

    private func decodingWithQueue() {
        if currentState != 1 { sendState(.preparing) }

        vFrame = av_frame_alloc()
        aFrame = av_frame_alloc()
        packetQueue = []

        if let vCtx = pVCtx {
            outputFrameSize = CGSize(width: CGFloat(vCtx.pointee.width), height: CGFloat(vCtx.pointee.height))
        }
        log("FFmpeg## Video Resolution: \(Int(outputFrameSize.width)) x \(Int(outputFrameSize.height))")

        readQueue.async { [weak self] in self?.readThread() }

        if currentState != 2 { sendState(.readyToPlay) }

        outerLoop: while !decodingStopped {
            queueCondition.lock()

            var wasPaused = false
            while !decodingStopped && (isPaused || packetQueue.isEmpty) {
                // 큐가 비었고 EOF에 도달했으면 → 영상 끝까지 재생 완료
                if !isPaused && packetQueue.isEmpty && eofReached {
                    queueCondition.unlock()
                    stopDecoding()
                    if currentState != 6 { sendState(.playedToTheEnd) }
                    break outerLoop
                }

                if isPaused {
                    wasPaused = true
                    if isPlayingInternal {
                        isPlayingInternal = false
                        if player?.isPlaying == true { player?.stop() }
                        if currentState != 5 { sendState(.paused) }
                    }
                    if isSeeking {
                        log("FFmpeg## readSeek")
                        // 1st flush 전에 상태 캡처:
                        //   queueFullSince: readThread가 signal 받으면 0으로 초기화됨
                        //   eofReached: 서버 BYE/EOF로 세션이 이미 끊어진 경우
                        capturedQueueFullSince = queueFullSince
                        capturedEOF = eofReached
                        // 큐에 남은 패킷 전부 폐기 (1차)
                        for pkt in packetQueue {
                            var p: UnsafeMutablePointer<AVPacket>? = pkt
                            av_packet_free(&p)
                        }
                        packetQueue.removeAll()
                        let target = seekTarget
                        isSeeking = false
                        queueCondition.signal()  // read thread 깨우기 (큐 공간 생김)
                        queueCondition.unlock()

                        // readSeek 내부: readContextLock으로 av_seek_frame과 av_read_frame을 직렬화
                        readSeek(target)
                        firstAudioFrameSeen = false

                        // read thread가 seek 전 마지막으로 읽은 old-position 패킷을
                        // queueCondition 경합 타이밍에 따라 큐에 넣었을 수 있으므로 2차 플러시
                        queueCondition.lock()
                        for pkt in packetQueue {
                            var p: UnsafeMutablePointer<AVPacket>? = pkt
                            av_packet_free(&p)
                        }
                        packetQueue.removeAll()
                        // EOF 후 seek이면 read thread가 EOF 대기 중 → eofReached = false + signal로 재개
                        eofReached = false
                        queueCondition.signal()
                        wasPaused = false
                    }
                }

                queueCondition.wait()
            }

            if decodingStopped {
                queueCondition.unlock()
                break
            }

            // pause → resume 전환: A/V sync 재보정
            if !isPlayingInternal {
                isPlayingInternal = true
                if wasPaused { firstAudioFrameSeen = false }
                if player != nil && player?.isPlaying != true { player?.play() }
                if currentState != 4 { sendState(.bufferFinished) }
                if currentState != 2 { sendState(.readyToPlay) }
            }

            // 큐에서 패킷 꺼내기
            let pkt = packetQueue.removeFirst()
            queueCondition.signal()  // read thread에 큐 공간 생겼음을 알림
            queueCondition.unlock()

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                delegate?.receivedVideoSize(outputFrameSize)
            }

            if pkt.pointee.stream_index == vidx, let vCtx = pVCtx, let vF = vFrame {
                if avcodec_send_packet(vCtx, pkt) >= 0,
                   avcodec_receive_frame(vCtx, vF) >= 0 {
                    if let vStream = pVStream {
                        getCurrentTime(vF, stream: vStream)
                        let videoPTS = vF.pointee.pts != kFFmpegNoPTSValue
                            ? vF.pointee.pts : vF.pointee.best_effort_timestamp
                        if videoPTS != kFFmpegNoPTSValue {
                            let tb = vStream.pointee.time_base
                            let ptsSec = Double(videoPTS) * Double(tb.num) / Double(tb.den)
                            let now = CFAbsoluteTimeGetCurrent()
                            if aidx < 0 {
                                // 오디오 없는 영상(타임랩스): 비디오 PTS가 master clock
                                if !firstAudioFrameSeen {
                                    firstAudioFrameSeen = true
                                    decodingStartWallTime = now
                                    decodingStartPTS = ptsSec
                                } else {
                                    let sleepSec = (ptsSec - decodingStartPTS) / playbackRate - (now - decodingStartWallTime)
                                    if sleepSec > 0.001 && sleepSec < 2.0 {
                                        usleep(UInt32(sleepSec * 1_000_000))
                                    }
                                }
                            } else if firstAudioFrameSeen {
                                // 오디오 있는 영상: 오디오 baseline으로 비디오 PTS throttle
                                // fragmented MP4 등 chunk 단위 패킷 구조에서 비디오가 burst로
                                // 몰려오는 경우 방지 (오디오만 끊기지 않고 비디오가 끊기는 현상)
                                let sleepSec = (ptsSec - decodingStartPTS) / playbackRate - (now - decodingStartWallTime)
                                if sleepSec > 0.001 && sleepSec < 1.0 {
                                    usleep(UInt32(sleepSec * 1_000_000))
                                }
                            }
                        }
                    }
                    drawImage()
                }
            }

            if pkt.pointee.stream_index == aidx, let aCtx = pACtx, let aF = aFrame {
                if avcodec_send_packet(aCtx, pkt) >= 0 {
                    while avcodec_receive_frame(aCtx, aF) == 0 {
                        // AV sync: audio PTS 기반으로 decode loop 속도 제어
                        let syncPTS = aF.pointee.pts != kFFmpegNoPTSValue
                            ? aF.pointee.pts : aF.pointee.best_effort_timestamp
                        if syncPTS != kFFmpegNoPTSValue, let aStream = pAStream {
                            let tb = aStream.pointee.time_base
                            let ptsSec = Double(syncPTS) * Double(tb.num) / Double(tb.den)
                            let now = CFAbsoluteTimeGetCurrent()
                            if !firstAudioFrameSeen {
                                firstAudioFrameSeen = true
                                decodingStartWallTime = now
                                decodingStartPTS = ptsSec
                            } else {
                                // playbackRate 반영: varispeed가 0.5x로 오디오를 느리게 재생하면
                                // 디코더도 0.5x 속도로 실행해야 video와 sync가 맞음
                                let sleepSec = (ptsSec - decodingStartPTS) / playbackRate - (now - decodingStartWallTime)
                                if sleepSec > 0.001 && sleepSec < 1.0 {
                                    usleep(UInt32(sleepSec * 1_000_000))
                                }
                            }
                        }
                        if let aStream = pAStream { getCurrentTime(aF, stream: aStream) }
                        drawAudio()
                    }
                }
            }

            var toFree: UnsafeMutablePointer<AVPacket>? = pkt
            av_packet_free(&toFree)
        }

        // Read thread가 av_read_frame 중일 수 있으므로 완전히 종료될 때까지 대기.
        // clearResources()에서 pFormatContext를 해제하기 전에 반드시 read thread가 끝나야 함.
        readQueue.sync {}

        // readThread 종료 후 큐에 남은 패킷 해제.
        // decodingStopped로 루프가 중단되면 packetQueue가 비워지지 않은 채 탈출하므로
        // 여기서 명시적으로 해제해야 함. readThread가 완전히 끝난 뒤라 락 불필요.
        for pkt in packetQueue {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            av_packet_free(&p)
        }
        packetQueue.removeAll()

        clearResources()
    }

    // 기존 단일 루프 방식: av_read_pause/av_read_play로 서버 제어
    private func decodingOriginal() {
        if currentState != 1 { sendState(.preparing) }

        vFrame = av_frame_alloc()
        aFrame = av_frame_alloc()
        packet = av_packet_alloc()

        if let vCtx = pVCtx {
            outputFrameSize = CGSize(width: CGFloat(vCtx.pointee.width), height: CGFloat(vCtx.pointee.height))
        }
        log("FFmpeg## Video Resolution: \(Int(outputFrameSize.width)) x \(Int(outputFrameSize.height))")

        while !decodingStopped, pFormatContext != nil {
            if currentState != 2 { sendState(.readyToPlay) }

            while !decodingStopped, let pkt = packet, readFrame(pkt) >= 0 {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    delegate?.receivedVideoSize(outputFrameSize)
                }

                queueCondition.lock()
                if !decodingStopped && isPaused {
                    if isPlayingInternal {
                        _ = readPause()
                        if player?.isPlaying == true { player?.stop() }
                    }
                }
                while !decodingStopped && isPaused {
                    if isSeeking {
                        // readSeek 내부에서 DispatchQueue.main.sync를 호출하므로
                        // queueCondition을 잡은 채로 호출하면 main thread가 seek() →
                        // queueCondition.lock() 시도 시 데드락 발생 → 락 해제 후 호출
                        let target = seekTarget
                        isSeeking = false
                        queueCondition.unlock()
                        log("FFmpeg## readSeek")
                        _ = readSeek(target)
                        queueCondition.lock()
                        continue
                    }
                    queueCondition.wait()
                }
                // pause/seek/resume이 모두 디코딩 루프보다 먼저 실행된 경우 처리
                var playingSeekTarget: Double = -1
                if isSeeking {
                    playingSeekTarget = seekTarget
                    isSeeking = false
                    if player?.isPlaying == true { player?.stop() }
                }
                queueCondition.unlock()
                if playingSeekTarget >= 0 {
                    log("FFmpeg## readSeek (playing)")
                    _ = readSeek(playingSeekTarget)
                }

                if !isPlayingInternal {
                    _ = readPlay()
                    if currentState != 2 { sendState(.readyToPlay) }
                    avcodec_flush_buffers(pVCtx)
                    frameStartPTS = -1
                }

                guard let pkt = packet else { continue }

                if pkt.pointee.stream_index == vidx, let vCtx = pVCtx, let vF = vFrame {
                    if avcodec_send_packet(vCtx, pkt) >= 0,
                       avcodec_receive_frame(vCtx, vF) >= 0 {
                        if let vStream = pVStream {
                            getCurrentTime(vF, stream: vStream)
                            throttleVideo(frame: vF, stream: vStream)
                        }
                        drawImage()
                    }
                }
                if pkt.pointee.stream_index == aidx, let aCtx = pACtx, let aF = aFrame {
                    if avcodec_send_packet(aCtx, pkt) >= 0 {
                        while avcodec_receive_frame(aCtx, aF) == 0 {
                            drawAudio()
                        }
                    }
                }
                av_packet_unref(pkt)
            }
        }
        clearResources()
    }

    // MARK: - Private: Decode helpers

    @discardableResult
    private func readFrame(_ pkt: UnsafeMutablePointer<AVPacket>) -> Int32 {
        guard pFormatContext != nil else { return -1 }
        let ret = av_read_frame(pFormatContext, pkt)
        if ret == kFFmpegErrorEOF {
            log("FFmpeg## readFrame EOF")
            stopDecoding()
            if currentState != 6 { sendState(.playedToTheEnd) }
        }
        return ret
    }

    @discardableResult
    private func readPlay() -> Int32 {
        log("FFmpeg## readPlay")
        isPlayingInternal = true
        if currentState != 4 { sendState(.bufferFinished) }
        guard sourceURL.hasPrefix("rtsp"), rtspPaused else { return 0 }
        rtspPaused = false
        let ret = av_read_play(pFormatContext)
        if ret < 0 {
            log("FFmpeg## av_read_play error \(ret)")
            if currentState != 7 { sendState(.error) }
        } else {
            log("FFmpeg## av_read_play: \(ret)")
            if currentState != 4 { sendState(.bufferFinished) }
        }
        return ret
    }

    @discardableResult
    private func readPause() -> Int32 {
        log("FFmpeg## readPause")
        isPlayingInternal = false
        if currentState != 5 { sendState(.paused) }
        guard sourceURL.hasPrefix("rtsp"), !rtspPaused else { return 0 }
        rtspPaused = true
        let ret = av_read_pause(pFormatContext)
        if ret < 0 {
            log("FFmpeg## av_read_pause error \(ret)")
            if currentState != 7 { sendState(.error) }
        } else {
            log("FFmpeg## av_read_pause: \(ret)")
            if currentState != 5 { sendState(.paused) }
        }
        return ret
    }

    @discardableResult
    private func readSeek(_ seconds: Double) -> Int32 {
        guard seconds >= 0, pFormatContext != nil else {
            log("FFmpeg## Invalid seek time or context is NULL")
            if currentState != 7 { sendState(.error) }
            return -1
        }

        lastRescaledPTS = -1
        lastRescaledAudioPTS = -1
        ptsOffset = 0
        hasPendingSeek = true
        pendingSeekSeconds = seconds
        frameStartPTS = -1  // seek 후 타이밍 기준점 리셋

        // RTSP recorded 스트림: 세션이 죽은 경우 reconnect 후 seek.
        // av_seek_frame은 죽은 세션에서도 0을 리턴하지만, 이후 av_read_frame이 무한 hang되기 때문.
        // 세션 사망 판단 조건 (OR):
        //   1. 서버 BYE/EOF — 서버가 명시적으로 세션을 종료함
        //   2. 큐가 40초 이상 꽉 차 있었음 — av_read_frame이 오래 멈춰 keepalive 끊김
        if usePacketQueue && sourceURL.hasPrefix("rtsp") {
            let wasEOF = capturedEOF
            capturedEOF = false
            let cqfs = capturedQueueFullSince
            capturedQueueFullSince = 0
            let queueBlockedDuration = cqfs > 0 ? CFAbsoluteTimeGetCurrent() - cqfs : 0
            let sessionLikelyDead = wasEOF || queueBlockedDuration > 40.0
            if sessionLikelyDead {
                let reason = wasEOF ? "server BYE/EOF" : "queue blocked \(String(format: "%.1f", queueBlockedDuration))s"
                log("FFmpeg## RTSP seek via reconnect (\(reason))")
                let ret = reconnectAndSeek(seconds)
                if ret >= 0 {
                    hasEverSeeked = true
                    DispatchQueue.main.sync { [weak self] in
                        self?.delegate?.receivedSeekingState(true)
                    }
                } else {
                    log("FFmpeg## RTSP reconnect+seek failed: \(ret)")
                    if currentState != 7 { sendState(.error) }
                    hasPendingSeek = false
                }
                return ret
            }
            log("FFmpeg## RTSP seek via av_seek_frame (queue blocked \(String(format: "%.1f", queueBlockedDuration))s)")
        }

        let timestamp = Int64(seconds * Double(AV_TIME_BASE))
        if (pVCtx != nil) { avcodec_flush_buffers(pVCtx) }
        if (pACtx != nil) { avcodec_flush_buffers(pACtx) }

        // readContextLock: readThread의 av_read_frame과 av_seek_frame이 동시에 실행되면
        // pFormatContext 내부 상태가 깨져 PPS/SPS 손실 → 여기서 직렬화
        let lockWaitStart = CFAbsoluteTimeGetCurrent()
        readContextLock.lock()
        let lockWaitDuration = CFAbsoluteTimeGetCurrent() - lockWaitStart

        // RTSP: 락 대기 시간이 길면 readContextLock 대기 중 BYE로 세션이 죽은 것.
        // av_seek_frame을 호출하면 성공(0)을 반환해도 이후 av_read_frame이 hang됨.
        // 락 대기 자체가 세션 사망의 신호이므로 av_seek_frame 없이 즉시 reconnect.
        if usePacketQueue && sourceURL.hasPrefix("rtsp") && lockWaitDuration > 1.5 {
            readContextLock.unlock()
            log("FFmpeg## RTSP readContextLock wait \(String(format: "%.2f", lockWaitDuration))s → session dead, reconnecting")
            return reconnectAndSeek(seconds)
        }

        let ret = av_seek_frame(pFormatContext, -1, timestamp,
                                AVSEEK_FLAG_BACKWARD | AVSEEK_FLAG_ANY)
        readContextLock.unlock()
        log("FFmpeg## av_seek_frame to \(String(format: "%.2f", seconds)) sec (ts: \(timestamp)): \(ret)")

        // RTSP: 락 대기 시간은 짧았지만 av_seek_frame 실행 중 BYE가 도착한 경우.
        // readThread가 eofReached를 세팅하기 전에 체크하는 race가 있으나,
        // lockWait 체크가 주요 케이스를 커버하므로 보조 안전망으로 유지.
        if usePacketQueue && sourceURL.hasPrefix("rtsp") && ret >= 0 {
            queueCondition.lock()
            let diedDuringSeek = eofReached
            queueCondition.unlock()
            if diedDuringSeek {
                log("FFmpeg## RTSP session died during av_seek_frame → reconnecting")
                return reconnectAndSeek(seconds)
            }
        }

        if ret < 0 {
            log("FFmpeg## Seek failed")
            if currentState != 7 { sendState(.error) }
            hasPendingSeek = false
        } else {
            hasEverSeeked = true
            DispatchQueue.main.sync { [weak self] in
                self?.delegate?.receivedSeekingState(true)
            }
        }
        return ret
    }

    @discardableResult
    private func reconnectAndSeek(_ seconds: Double) -> Int32 {
        guard !decodingStopped else { return -1 }
        log("FFmpeg## reconnectAndSeek: \(String(format: "%.2f", seconds))s")

        // 1. Force readThread to exit:
        //    - Install interrupt callback on the existing context (needInterrupt=false일 때도)
        //      so that stoppedFlag=true can interrupt a hanging av_read_frame on a dead RTSP conn.
        //    - forceReadThreadRestart wakes condition-waiting readThread without touching decodingStopped.
        pFormatContext?.pointee.interrupt_callback.callback = ffmpeg_interrupt_check
        pFormatContext?.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(stoppedFlag)
        stoppedFlag.pointee = true
        queueCondition.lock()
        forceReadThreadRestart = true
        queueCondition.broadcast()
        queueCondition.unlock()

        // 2. Wait for readThread to fully exit before touching pFormatContext
        readQueue.sync {}

        stoppedFlag.pointee = false
        forceReadThreadRestart = false

        // 3. Clear remaining packets (may contain stale pre-reconnect data)
        queueCondition.lock()
        for pkt in packetQueue {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            av_packet_free(&p)
        }
        packetQueue.removeAll()
        eofReached = false
        queueCondition.unlock()

        // 4. Close old context
        readContextLock.lock()
        avformat_close_input(&pFormatContext)
        readContextLock.unlock()

        // 5. Reopen connection with saved URL and options.
        //    Always install interrupt callback on new context — needed for subsequent reconnects
        //    and for stopDecoding to interrupt av_read_frame.
        pFormatContext = avformat_alloc_context()
        pFormatContext?.pointee.interrupt_callback.callback = ffmpeg_interrupt_check
        pFormatContext?.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(stoppedFlag)

        var opts: OpaquePointer? = nil
        for (key, value) in streamOptions {
            key.withCString { keyPtr in
                value.withCString { valuePtr in
                    _ = av_dict_set(&opts, keyPtr, valuePtr, 0)
                }
            }
        }

        var ret = sourceURL.withCString { avformat_open_input(&pFormatContext, $0, nil, &opts) }
        av_dict_free(&opts)

        if ret < 0 {
            log("FFmpeg## reconnect: avformat_open_input failed: \(ret)")
            return ret
        }

        // avformat_find_stream_info 생략:
        //   RTSP는 avformat_open_input에서 SDP로 스트림 정보를 수신하므로 별도 프로빙 불필요.
        //   find_stream_info는 미디어 패킷을 기다리므로 수십 초 hang 가능 → seek 응답성 파괴.
        //   코덱 컨텍스트(pVCtx/pACtx)는 최초 openCodec에서 이미 설정됨 — 재사용.

        // 6. Update stream references to new context (SDP에서 스트림 순서 동일)
        if let ctx = pFormatContext {
            if vidx >= 0, Int(vidx) < Int(ctx.pointee.nb_streams) {
                pVStream = ctx.pointee.streams[Int(vidx)]
            }
            if aidx >= 0, Int(aidx) < Int(ctx.pointee.nb_streams) {
                pAStream = ctx.pointee.streams[Int(aidx)]
            }
        }

        // 7. Flush codec buffers and seek to target
        if pVCtx != nil { avcodec_flush_buffers(pVCtx) }
        if pACtx != nil { avcodec_flush_buffers(pACtx) }

        let timestamp = Int64(seconds * Double(AV_TIME_BASE))
        ret = av_seek_frame(pFormatContext, -1, timestamp,
                            AVSEEK_FLAG_BACKWARD | AVSEEK_FLAG_ANY)
        log("FFmpeg## reconnectAndSeek av_seek_frame to \(String(format: "%.2f", seconds))s: \(ret)")

        // 8. Restart readThread only on success
        if ret >= 0 {
            readQueue.async { [weak self] in self?.readThread() }
        }

        return ret
    }

    // MARK: - Private: Time / Video / Audio

    private func getCurrentTime(_ frame: UnsafeMutablePointer<AVFrame>,
                                 stream: UnsafeMutablePointer<AVStream>) {
        if hasEverSeeked {
            let totalDuration = (pFormatContext?.pointee.duration ?? 0) / Int64(AV_TIME_BASE)
            let rawPts = frame.pointee.pts != kFFmpegNoPTSValue
                ? frame.pointee.pts
                : frame.pointee.best_effort_timestamp

            let isAudioStream = stream.pointee.index == Int32(aidx)
            let currentTime: Int64
            if rawPts == kFFmpegNoPTSValue {
                let lastPTS = isAudioStream ? lastRescaledAudioPTS : lastRescaledPTS
                currentTime = lastPTS != -1 ? (lastPTS + ptsOffset) : 0
            } else {
                let rescaled = rescaleQ(rawPts, stream.pointee.time_base,
                                        AVRational(num: 1, den: 1))
                if hasPendingSeek {
                    ptsOffset = Int64(pendingSeekSeconds) - rescaled
                    hasPendingSeek = false
                    if isAudioStream { lastRescaledAudioPTS = rescaled }
                    else { lastRescaledPTS = rescaled }
                } else {
                    let lastPTS = isAudioStream ? lastRescaledAudioPTS : lastRescaledPTS
                    if lastPTS != -1 && rescaled < lastPTS {
                        ptsOffset += lastPTS
                    }
                    if isAudioStream { lastRescaledAudioPTS = rescaled }
                    else { lastRescaledPTS = rescaled }
                }
                currentTime = rescaled + ptsOffset
            }

            DispatchQueue.main.async { [weak self] in
                self?.delegate?.receivedCurrentTime(currentTime, duration: totalDuration)
            }
        } else {
            // 비디오가 있으면 오디오 PTS는 무시 — 두 스트림의 RTP 타임스탬프 기준이 달라
            // 교차 호출 시 currentTime이 1↔2처럼 진동하는 현상 방지
            if vidx >= 0 && stream.pointee.index != Int32(vidx) { return }
            guard frame.pointee.pkt_dts != 0 || frame.pointee.pts != 0 else { return }
            let pts = frame.pointee.pts == kFFmpegNoPTSValue
                ? frame.pointee.pkt_dts
                : frame.pointee.pts
            guard pts != kFFmpegNoPTSValue else { return }

            var currentTime = rescaleQ(pts, stream.pointee.time_base,
                                       AVRational(num: 1, den: 1000))
            var duration: Int64 = 0
            if let ctx = pFormatContext, ctx.pointee.duration > 0 {
                duration = rescaleQ(ctx.pointee.duration,
                                    AVRational(num: 1, den: Int32(AV_TIME_BASE)),
                                    AVRational(num: 1, den: 1000))
            }
            currentTime /= 1000
            duration /= 1000

            DispatchQueue.main.async { [weak self] in
                self?.delegate?.receivedCurrentTime(currentTime, duration: duration)
            }
        }
    }

    private func drawImage() {
        guard !decodingStopped, let vF = vFrame, pVCtx != nil else { return }

        // VideoToolbox: data[3]의 CVPixelBuffer를 직접 CIImage로 변환
        // av_hwframe_transfer_data(GPU→CPU 5.5MB) + sws_scale(14MB) + Data 복사를 모두 생략
        if vF.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            guard let rawPtr = vF.pointee.data.3 else { return }
            // 다음 avcodec_receive_frame이 vFrame을 덮어쓰기 전에 main thread 블록이
            // 실행될 보장이 없으므로 CVPixelBuffer를 명시적으로 retain
            let retained = Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(rawPtr)).retain()
            DispatchQueue.main.async { [weak self] in
                let pixelBuffer = retained.takeRetainedValue()
                guard let self, !decodingStopped else { return }
                var ci = CIImage(cvPixelBuffer: pixelBuffer)
                if rotationDegrees == 90 || rotationDegrees == 270 {
                    let radians: CGFloat = rotationDegrees == 90 ? -.pi / 2 : .pi / 2
                    let rotated = ci.transformed(by: CGAffineTransform(rotationAngle: radians))
                    ci = rotated.transformed(by: CGAffineTransform(translationX: -rotated.extent.minX,
                                                                    y: -rotated.extent.minY))
                }
                if forceAspectRatio16by9 { ci = stretchTo16by9(ci) }
                delegate?.receivedDecodedCIImage(ci)
            }
            return
        }

        // Software decode: swscale → RGBA → CIImage
        let width = vF.pointee.width
        let height = vF.pointee.height
        let frameFmt = AVPixelFormat(rawValue: vF.pointee.format)

        if swsCtx == nil {
            swsCtx = sws_getContext(
                width, height, frameFmt,
                Int32(outputFrameSize.width), Int32(outputFrameSize.height),
                AV_PIX_FMT_RGBA, SWS_FAST_BILINEAR, nil, nil, nil
            )
            dst_data.withUnsafeMutableBufferPointer { dataBuf in
                dst_linesize.withUnsafeMutableBufferPointer { sizeBuf in
                    _ = av_image_alloc(dataBuf.baseAddress, sizeBuf.baseAddress,
                                       Int32(outputFrameSize.width), Int32(outputFrameSize.height),
                                       AV_PIX_FMT_RGBA, 1)
                }
            }
        }

        var srcData = [UnsafePointer<UInt8>?](repeating: nil, count: 8)
        withUnsafeBytes(of: vF.pointee.data) { raw in
            let ptrs = raw.bindMemory(to: UnsafePointer<UInt8>?.self)
            for i in 0..<min(8, ptrs.count) { srcData[i] = ptrs[i] }
        }
        var srcStride = [Int32](repeating: 0, count: 8)
        withUnsafeBytes(of: vF.pointee.linesize) { raw in
            let sizes = raw.bindMemory(to: Int32.self)
            for i in 0..<min(8, sizes.count) { srcStride[i] = sizes[i] }
        }

        srcData.withUnsafeBufferPointer { srcBuf in
            srcStride.withUnsafeBufferPointer { strideBuf in
                dst_data.withUnsafeBufferPointer { dstBuf in
                    dst_linesize.withUnsafeBufferPointer { dstStrideBuf in
                        _ = sws_scale(swsCtx, srcBuf.baseAddress, strideBuf.baseAddress,
                                      0, height, dstBuf.baseAddress, dstStrideBuf.baseAddress)
                    }
                }
            }
        }

        guard let firstPtr = dst_data[0] else { return }
        let linesize = dst_linesize[0]
        let imageData = Data(bytes: firstPtr, count: Int(linesize) * Int(height))

        DispatchQueue.main.async { [weak self] in
            guard let self, !decodingStopped else { return }
            var ci = CIImage(bitmapData: imageData,
                             bytesPerRow: Int(linesize),
                             size: CGSize(width: Int(width), height: Int(height)),
                             format: .RGBA8,
                             colorSpace: CGColorSpaceCreateDeviceRGB())
            if rotationDegrees == 90 || rotationDegrees == 270 {
                let radians: CGFloat = rotationDegrees == 90 ? -.pi / 2 : .pi / 2
                let rotated = ci.transformed(by: CGAffineTransform(rotationAngle: radians))
                ci = rotated.transformed(by: CGAffineTransform(translationX: -rotated.extent.minX,
                                                                y: -rotated.extent.minY))
            }
            if forceAspectRatio16by9 { ci = stretchTo16by9(ci) }
            delegate?.receivedDecodedCIImage(ci)
        }
    }

    private func stretchTo16by9(_ ci: CIImage) -> CIImage {
        let extent = ci.extent
        let targetRatio: CGFloat = 16.0 / 9.0
        let currentRatio = extent.width / extent.height
        guard abs(currentRatio - targetRatio) > 0.001 else { return ci }
        let scaleY = (extent.width / targetRatio) / extent.height
        return ci.transformed(by: CGAffineTransform(scaleX: 1.0, y: scaleY))
    }

    private func drawAudio() {
        guard !decodingStopped, let aF = aFrame, let aCtx = pACtx else { return }

        let sampleFmt = aCtx.pointee.sample_fmt
        let nbSamples = Int(aF.pointee.nb_samples)
        let nbChannels = Int(aCtx.pointee.ch_layout.nb_channels)
        let sampleRate = Double(aF.pointee.sample_rate)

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
            vsNode.pitch = 0  // 음높이 고정 (rate만 변경)
            engine = eng
            player = pNode
            varispeedNode = vsNode
            eng.attach(pNode)
            eng.attach(vsNode)
            eng.connect(pNode, to: vsNode, format: format)
            eng.connect(vsNode, to: eng.mainMixerNode, format: format)
            eng.prepare()
            do {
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

        // Extract per-plane data pointers from AVFrame's fixed-size tuple
        var srcPlanes = [UnsafeMutablePointer<UInt8>?](repeating: nil, count: 8)
        withUnsafeBytes(of: aF.pointee.data) { raw in
            let ptrs = raw.bindMemory(to: UnsafeMutablePointer<UInt8>?.self)
            for i in 0..<min(8, ptrs.count) { srcPlanes[i] = ptrs[i] }
        }

        let isPlanar = av_sample_fmt_is_planar(sampleFmt) != 0

        // Fill stereo output; mono input is duplicated to both channels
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

    // MARK: - Private: PTS-based frame timing

    // RTSP 스트림은 네트워크 자체가 패킷 속도를 제한하므로 추가 조절 불필요.
    // file:// / http:// 는 av_read_frame이 즉시 리턴하기 때문에 PTS를 보고 슬립해야 함.
    private func throttleVideo(frame: UnsafeMutablePointer<AVFrame>,
                                stream: UnsafeMutablePointer<AVStream>) {
        guard !sourceURL.hasPrefix("rtsp") else { return }

        let pts = frame.pointee.best_effort_timestamp != kFFmpegNoPTSValue
            ? frame.pointee.best_effort_timestamp
            : frame.pointee.pts
        guard pts != kFFmpegNoPTSValue, pts > 0 else { return }

        let timeBaseD = Double(stream.pointee.time_base.num) / Double(stream.pointee.time_base.den)
        let ptsSeconds = Double(pts) * timeBaseD

        if frameStartPTS < 0 {
            frameStartWallTime = CFAbsoluteTimeGetCurrent()
            frameStartPTS = ptsSeconds
            return
        }

        let elapsed = ptsSeconds - frameStartPTS
        let targetWall = frameStartWallTime + elapsed / playbackRate
        let now = CFAbsoluteTimeGetCurrent()
        let sleepSec = targetWall - now
        if sleepSec > 0.001 {
            usleep(UInt32(min(sleepSec, 1.0) * 1_000_000))
        }
    }

    // MARK: - Private: av_rescale_q equivalent using av_rescale_rnd (avoids static inline)

    private func rescaleQ(_ a: Int64, _ bq: AVRational, _ cq: AVRational) -> Int64 {
        let num = Int64(bq.num) * Int64(cq.den)
        let den = Int64(bq.den) * Int64(cq.num)
        return av_rescale_rnd(a, num, den, AV_ROUND_NEAR_INF)
    }

    // MARK: - Private: Cleanup

    private func clearResources() {
        log("FFmpeg## clear")
        av_frame_free(&vFrame)
        av_frame_free(&aFrame)
        if packet != nil { av_packet_free(&packet) }
        if pVCtx != nil { avcodec_close(pVCtx); avcodec_free_context(&pVCtx) }
        if pACtx != nil { avcodec_close(pACtx); avcodec_free_context(&pACtx) }
        avformat_close_input(&pFormatContext)
        if let ctx = swsCtx { sws_freeContext(ctx); swsCtx = nil }
        if let ptr = dst_data[0] { av_free(UnsafeMutableRawPointer(ptr)); dst_data[0] = nil }
        if engine?.isRunning == true { engine?.stop() }
        if player?.isPlaying == true { player?.stop() }
        varispeedNode = nil
        ffmpeg_remove_log_callback()
    }

    private func sendState(_ state: PlayerState) {
        currentState = state.rawValue
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.receivedState(state)
        }
    }
}
