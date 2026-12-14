import Foundation
import os
import QuartzCore

/// 영상 하나의 소리 파형. 영상 전체 길이에 맞춘 칸(초당 25)에서 읽은 범위만 채운다.
/// 파형은 저절로 만들지 않는다: 타임라인 구간을 누르면 그 구간 중 아직 안 읽은 부분만 읽는다.
/// 소리가 영상 사이사이에 섞여 있어 그 범위의 파일을 다 읽게 되므로(NAS 의 9GB 영상 전체 ≈ 수 분)
/// 한 번에 하나만 읽고, 썸네일을 만들거나 변환하는 동안에는 쉬었다가 멈춘 자리부터 잇는다.
/// 읽은 범위는 영상 목록이 기억해서(앱이 켜 있는 동안) 다른 구간 · 다른 프로젝트에서 그대로 쓴다
struct SourceWave {
    var peak: [Float]
    var rms: [Float]
    /// 영상 길이 (초)
    var duration: Double
    /// 읽은 범위 (초, 겹치지 않게 정리)
    var covered: [ClosedRange<Double>] = []

    init(duration: Double) {
        self.duration = duration
        let n = Waveform.bucketCount(for: duration)
        peak = [Float](repeating: 0, count: n)
        rms = [Float](repeating: 0, count: n)
    }

    /// 초당 칸 수
    var scale: Double { Double(peak.count) / max(0.001, duration) }

    /// 영상 안 [start, end) 에 해당하는 칸 범위
    func range(_ start: Double, _ end: Double) -> Range<Int> {
        let a = max(0, min(peak.count, Int(start * scale)))
        let b = max(a, min(peak.count, Int((end * scale).rounded(.up))))
        return a..<b
    }

    func isCovered(_ t: Double) -> Bool { covered.contains { $0.contains(t) } }

    /// [start, end] 중 읽은 비율
    func coveredFraction(_ start: Double, _ end: Double) -> Double {
        guard end > start else { return 1 }
        let sum = covered.reduce(0.0) { $0 + max(0, min(end, $1.upperBound) - max(start, $1.lowerBound)) }
        return min(1, sum / (end - start))
    }

    mutating func cover(_ start: Double, _ end: Double) {
        guard end > start else { return }
        covered = WaveRanges.union(covered + [start...end])
    }

    /// 다른 곳(정해진 칸 시작 first)에서 읽어 온 값을 넣는다. 경계 칸은 양쪽이 반씩 채우므로 큰 값을 둔다
    mutating func merge(first: Int, peak p: [Float], rms r: [Float], upTo last: Int) {
        let end = min(peak.count, first + p.count, last)
        guard first < end else { return }
        for k in first..<end {
            let i = k - first
            if p[i] > peak[k] { peak[k] = p[i] }
            if r[i] > rms[k] { rms[k] = r[i] }
        }
    }
}

/// 초 범위 목록 계산 (합치기 · 빼기)
enum WaveRanges {
    static func union(_ list: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        var out: [ClosedRange<Double>] = []
        for r in list.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = out.last, r.lowerBound <= last.upperBound + 0.05 {
                out[out.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// start...end 에서 list 를 뺀 나머지 (0.1초보다 짧은 조각은 버림)
    static func subtract(_ list: [ClosedRange<Double>], from start: Double, _ end: Double) -> [ClosedRange<Double>] {
        var rest: [ClosedRange<Double>] = []
        var t = start
        for r in union(list) where r.upperBound > t && r.lowerBound < end {
            if r.lowerBound > t { rest.append(t...r.lowerBound) }
            t = max(t, r.upperBound)
        }
        if t < end { rest.append(t...end) }
        return rest.filter { $0.upperBound - $0.lowerBound >= 0.1 }
    }
}

enum Waveform {
    /// 칸 수: 초당 25개 (3시간 넘으면 줄임)
    static func bucketCount(for length: Double) -> Int { min(270_000, max(200, Int(length * 25))) }

    /// 읽은 조각: 영상 전체 칸 중 first 부터의 값과, 어디까지 읽었는지(초)
    struct Piece {
        var first: Int
        var peak: [Float]
        var rms: [Float]
        var readUntil: Double
        /// 끝까지 읽었는지 (false = 멈춤 · 실패)
        var done: Bool
        /// 마지막 결과인지 (false = 읽는 중 중간 결과)
        var last = false
    }

    /// url 의 [start, end) 를 읽는다 (scale = 초당 칸 수). update 는 메인 스레드에서 0.5초마다 중간 결과를,
    /// 마지막에 done 결과(멈췄으면 done = false)를 받는다. stop() 이 true 면 그 자리에서 멈춘다
    static func read(url: URL, start: Double, end: Double, scale: Double,
                     stop: @escaping @Sendable () -> Bool, update: @escaping (Piece) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let result = compute(url: url, start: start, end: end, scale: scale, stop: stop) { partial in
                DispatchQueue.main.async { update(partial) }
            }
            var final = result
            final.last = true
            DispatchQueue.main.async { update(final) }
        }
    }

    private static func compute(url: URL, start: Double, end: Double, scale: Double, stop: () -> Bool, partial: (Piece) -> Void) -> Piece {
        let first = max(0, Int(start * scale))
        let count = max(1, Int((end * scale).rounded(.up)) - first)
        let failed = Piece(first: first, peak: [], rms: [], readUntil: start, done: false)
        guard end > start else { return failed }
        var fmt: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&fmt, url.path, nil, nil) == 0, let ctx = fmt else { return failed }
        defer { avformat_close_input(&fmt) }
        avformat_find_stream_info(ctx, nil)
        let index = av_find_best_stream(ctx, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0)
        guard index >= 0, let st = ctx.pointee.streams[Int(index)], let par = st.pointee.codecpar,
              let codec = avcodec_find_decoder(par.pointee.codec_id) else {
            return Piece(first: first, peak: [], rms: [], readUntil: end, done: true)  // 소리 없음 = 빈 파형
        }
        // 소리 스트림만 읽게 나머지는 버린다
        for i in 0..<Int(ctx.pointee.nb_streams) where i != Int(index) {
            ctx.pointee.streams[i]?.pointee.discard = AVDISCARD_ALL
        }
        var dec = avcodec_alloc_context3(codec)
        defer { avcodec_free_context(&dec) }
        guard let c = dec else { return failed }
        avcodec_parameters_to_context(c, par)
        c.pointee.pkt_timebase = st.pointee.time_base
        guard avcodec_open2(c, codec, nil) == 0 else { return failed }

        let offset = ctx.pointee.start_time != ienc_nopts() ? Double(ctx.pointee.start_time) / Double(AV_TIME_BASE) : 0
        let tb = av_q2d(st.pointee.time_base)
        // 시작 조금 앞으로 (실패하면 처음부터 읽으며 건너뜀: 색인 없는 FLV·RM)
        av_seek_frame(ctx, -1, Int64((start + offset - 0.5) * Double(AV_TIME_BASE)), AVSEEK_FLAG_BACKWARD)

        var peaks = [Float](repeating: 0, count: count)
        var squares = [Double](repeating: 0, count: count)
        var samples = [Int](repeating: 0, count: count)
        func snapshot(done: Bool) -> Piece {
            let rms = (0..<count).map { samples[$0] > 0 ? Float((squares[$0] / Double(samples[$0])).squareRoot()) : 0 }
            return Piece(first: first, peak: peaks.map { min(1, $0) }, rms: rms.map { min(1, $0) },
                         readUntil: done ? end : max(start, min(end, lastTime)), done: done)
        }
        var lastSent = CACurrentMediaTime()
        var pkt = av_packet_alloc()
        var frame = av_frame_alloc()
        var swr: OpaquePointer?
        var swrKey = ""
        defer { av_packet_free(&pkt); av_frame_free(&frame); swr_free(&swr) }
        var mono = [Float]()
        var done = false
        var lastTime = start

        func take(_ f: UnsafeMutablePointer<AVFrame>) {
            let rate = Int(f.pointee.sample_rate)
            let n = Int(f.pointee.nb_samples)
            guard rate > 0, n > 0 else { return }
            let pts = f.pointee.best_effort_timestamp
            let t0 = pts != ienc_nopts() ? Double(pts) * tb - offset : lastTime
            lastTime = t0 + Double(n) / Double(rate)
            if t0 > end { done = true; return }
            if lastTime < start { return }
            // 모노 float 로 (여러 채널은 섞음)
            let key = "\(rate)/\(f.pointee.format)/\(f.pointee.ch_layout.nb_channels)/\(f.pointee.ch_layout.u.mask)"
            if key != swrKey {
                swr_free(&swr)
                var outLayout = AVChannelLayout()
                av_channel_layout_default(&outLayout, 1)
                var inLayout = f.pointee.ch_layout
                guard swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLT, f.pointee.sample_rate, &inLayout,
                                          AVSampleFormat(rawValue: f.pointee.format), f.pointee.sample_rate, 0, nil) == 0,
                      swr_init(swr) == 0 else { swr_free(&swr); swrKey = ""; return }
                swrKey = key
            }
            let capacity = Int(swr_get_out_samples(swr, f.pointee.nb_samples))
            if mono.count < capacity { mono = [Float](repeating: 0, count: capacity) }
            let got: Int32 = mono.withUnsafeMutableBytes { buf in
                var out: UnsafeMutablePointer<UInt8>? = buf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                let input = UnsafeRawPointer(f.pointee.extended_data).assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
                return withUnsafeMutablePointer(to: &out) { swr_convert(swr, $0, Int32(capacity), input, f.pointee.nb_samples) }
            }
            guard got > 0 else { return }
            let step = 1.0 / Double(rate)
            for i in 0..<Int(got) {
                let t = t0 + Double(i) * step
                guard t >= start, t < end else { continue }
                let b = min(count - 1, max(0, Int(t * scale) - first))
                let x = mono[i]
                let v = abs(x)
                if v > peaks[b] { peaks[b] = v }
                squares[b] += Double(x * x)
                samples[b] += 1
            }
        }

        var packets = 0
        while !done, av_read_frame(ctx, pkt) >= 0 {
            defer { av_packet_unref(pkt) }
            packets += 1
            // 멈춤 (썸네일 · 변환이 먼저, 목록에서 뺌): 읽은 데까지 넘기고 끝. 이어 할 때 그 자리부터
            if packets % 32 == 0, stop() { return snapshot(done: false) }
            guard pkt!.pointee.stream_index == index else { continue }
            guard avcodec_send_packet(c, pkt) >= 0 else { continue }
            while !done, avcodec_receive_frame(c, frame) == 0 { take(frame!) }
            if CACurrentMediaTime() - lastSent > 0.5 {
                lastSent = CACurrentMediaTime()
                partial(snapshot(done: false))
            }
        }
        return snapshot(done: true)
    }
}
