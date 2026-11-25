import Foundation
import FFmpegHeaders
import FFmpegCBridge

/// 타임스탬프 추적 및 A/V 동기화 타이밍 계산 담당.
/// 모든 메서드는 디코딩 스레드에서만 호출해야 함.
final class PTSTracker {

    private var lastRescaledPTS: Int64 = -1
    private var lastRescaledAudioPTS: Int64 = -1
    private var ptsOffset: Int64 = 0
    private(set) var hasPendingSeek = false
    private var pendingSeekSeconds: Double = 0
    private(set) var hasEverSeeked = false

    // throttleVideo / decodingWithQueue AV sync 용
    private(set) var frameStartPTS: Double = -1
    private var frameStartWallTime: Double = 0
    private(set) var decodingStartWallTime: Double = 0
    private(set) var decodingStartPTS: Double = 0
    private(set) var firstAudioFrameSeen = false

    // MARK: - Lifecycle

    func reset() {
        lastRescaledPTS = -1
        lastRescaledAudioPTS = -1
        ptsOffset = 0
        hasPendingSeek = false
        pendingSeekSeconds = 0
        hasEverSeeked = false
        frameStartPTS = -1
        frameStartWallTime = 0
        decodingStartWallTime = 0
        decodingStartPTS = 0
        firstAudioFrameSeen = false
    }

    func prepareForSeek(seconds: Double) {
        lastRescaledPTS = -1
        lastRescaledAudioPTS = -1
        ptsOffset = 0
        hasPendingSeek = true
        pendingSeekSeconds = seconds
        frameStartPTS = -1
    }

    func resetAVSyncBaseline() {
        firstAudioFrameSeen = false
    }

    func resetThrottleBaseline() {
        frameStartPTS = -1
    }

    func resetForRateChange() {
        frameStartPTS = -1
        firstAudioFrameSeen = false
        lastRescaledAudioPTS = -1
    }

    // MARK: - Current Time

    /// (currentTime, duration) 쌍을 반환. 이 프레임을 무시해야 하면 nil 반환.
    func currentTime(frame: UnsafeMutablePointer<AVFrame>,
                     stream: UnsafeMutablePointer<AVStream>,
                     vidx: Int32,
                     aidx: Int32,
                     formatContext: UnsafeMutablePointer<AVFormatContext>) -> (Int64, Int64)? {

        if hasEverSeeked {
            return currentTimeAfterSeek(frame: frame, stream: stream,
                                        vidx: vidx, aidx: aidx, formatContext: formatContext)
        } else {
            return currentTimeBeforeSeek(frame: frame, stream: stream,
                                         vidx: vidx, aidx: aidx, formatContext: formatContext)
        }
    }

    private func currentTimeAfterSeek(frame: UnsafeMutablePointer<AVFrame>,
                                       stream: UnsafeMutablePointer<AVStream>,
                                       vidx: Int32, aidx: Int32,
                                       formatContext: UnsafeMutablePointer<AVFormatContext>) -> (Int64, Int64)? {

        let totalDuration = formatContext.pointee.duration / Int64(AV_TIME_BASE)
        let rawPts = frame.pointee.pts != kFFmpegNoPTSValue
            ? frame.pointee.pts
            : frame.pointee.best_effort_timestamp

        let isAudioStream = stream.pointee.index == Int32(aidx)
        // 비디오가 있으면 비디오 스트림이 authoritative
        let isAuthoritative = vidx < 0 || !isAudioStream

        let currentTime: Int64
        if rawPts == kFFmpegNoPTSValue {
            if !isAuthoritative { return nil }
            let lastPTS = isAudioStream ? lastRescaledAudioPTS : lastRescaledPTS
            currentTime = lastPTS != -1 ? (lastPTS + ptsOffset) : 0
        } else {
            let rescaled = rescaleQ(rawPts, stream.pointee.time_base,
                                    AVRational(num: 1, den: 1))
            if hasPendingSeek {
                if isAuthoritative {
                    ptsOffset = Int64(pendingSeekSeconds) - rescaled
                    hasPendingSeek = false
                }
                if isAudioStream { lastRescaledAudioPTS = rescaled }
                else { lastRescaledPTS = rescaled }
                if !isAuthoritative { return nil }
            } else {
                let lastPTS = isAudioStream ? lastRescaledAudioPTS : lastRescaledPTS
                if lastPTS != -1 && rescaled < lastPTS { ptsOffset += lastPTS }
                if isAudioStream { lastRescaledAudioPTS = rescaled }
                else { lastRescaledPTS = rescaled }
                if !isAuthoritative { return nil }
            }
            currentTime = rescaled + ptsOffset
        }

        return (currentTime, totalDuration)
    }

    private func currentTimeBeforeSeek(frame: UnsafeMutablePointer<AVFrame>,
                                        stream: UnsafeMutablePointer<AVStream>,
                                        vidx: Int32, aidx: Int32,
                                        formatContext: UnsafeMutablePointer<AVFormatContext>) -> (Int64, Int64)? {

        // 비디오가 있으면 오디오 PTS 무시 (두 스트림 RTP 기준이 달라 진동 방지)
        if vidx >= 0 && stream.pointee.index != Int32(vidx) { return nil }
        guard frame.pointee.pkt_dts != 0 || frame.pointee.pts != 0 else { return nil }

        let pts = frame.pointee.pts == kFFmpegNoPTSValue
            ? frame.pointee.pkt_dts
            : frame.pointee.pts
        guard pts != kFFmpegNoPTSValue else { return nil }

        var currentTime = rescaleQ(pts, stream.pointee.time_base,
                                   AVRational(num: 1, den: 1000))
        var duration: Int64 = 0
        if formatContext.pointee.duration > 0 {
            duration = rescaleQ(formatContext.pointee.duration,
                                AVRational(num: 1, den: Int32(AV_TIME_BASE)),
                                AVRational(num: 1, den: 1000))
        }
        currentTime /= 1000
        duration /= 1000

        return (currentTime, duration)
    }

    // MARK: - Frame Timing (decodingWithQueue AV sync)

    /// A/V sync용 sleep 시간(초)을 반환. 호출자가 usleep 수행.
    /// isAudioMaster=true면 오디오 PTS 기준, false면 비디오 단독 기준(오디오 없는 영상).
    func avSyncDelay(ptsSec: Double, playbackRate: Double) -> Double {
        let now = CFAbsoluteTimeGetCurrent()
        if !firstAudioFrameSeen {
            firstAudioFrameSeen = true
            decodingStartWallTime = now
            decodingStartPTS = ptsSec
            return 0
        }
        return (ptsSec - decodingStartPTS) / playbackRate - (now - decodingStartWallTime)
    }

    // MARK: - Frame Timing (decodingOriginal throttle)

    /// file:// / http:// 에서 비디오 프레임 속도 조절용 sleep 시간(초) 반환.
    func throttleDelay(frame: UnsafeMutablePointer<AVFrame>,
                       stream: UnsafeMutablePointer<AVStream>,
                       isRTSP: Bool,
                       playbackRate: Double) -> Double {
        guard !isRTSP else { return 0 }

        let pts = frame.pointee.best_effort_timestamp != kFFmpegNoPTSValue
            ? frame.pointee.best_effort_timestamp
            : frame.pointee.pts
        guard pts != kFFmpegNoPTSValue, pts > 0 else { return 0 }

        let timeBaseD = Double(stream.pointee.time_base.num) / Double(stream.pointee.time_base.den)
        let ptsSeconds = Double(pts) * timeBaseD

        if frameStartPTS < 0 {
            frameStartWallTime = CFAbsoluteTimeGetCurrent()
            frameStartPTS = ptsSeconds
            return 0
        }

        let elapsed = ptsSeconds - frameStartPTS
        let targetWall = frameStartWallTime + elapsed / playbackRate
        return targetWall - CFAbsoluteTimeGetCurrent()
    }

    // MARK: - Seek

    func markSeeked() {
        hasEverSeeked = true
    }

    func cancelPendingSeek() {
        hasPendingSeek = false
    }

    // MARK: - rescaleQ

    func rescaleQ(_ a: Int64, _ bq: AVRational, _ cq: AVRational) -> Int64 {
        let num = Int64(bq.num) * Int64(cq.den)
        let den = Int64(bq.den) * Int64(cq.num)
        return av_rescale_rnd(a, num, den, AV_ROUND_NEAR_INF)
    }
}
