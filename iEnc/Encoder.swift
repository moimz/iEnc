import AppKit
import Foundation
import Observation

/// 변환에 필요한 원본 정보 (해상도·화소 비율·프레임률·인터레이스·소리·자막·비트레이트)
struct SourceMeta {
    var width = 0
    var height = 0
    /// 영상 코덱 (AVCodecID 값, 0 = 영상 없음/모름). 원본 그대로 복사할 수 있는지 볼 때
    var videoCodec: UInt32 = 0
    /// 화소 가로세로 비율 (1 = 정사각)
    var sar = 1.0
    var fps = 0.0
    /// 소리 트랙들 (원본 순서)
    var audioTracks: [AudioTrack] = []
    var hasAudio: Bool { !audioTracks.isEmpty }
    var bitRate = 0.0
    /// 자막 트랙들 (원본 순서)
    var subtitles: [SubtitleTrack] = []
    /// 챕터(목차): 시각은 앱의 영상 시각 (파일 시작 시각을 뺀 값)
    var chapters: [Chapter] = []

    /// 폰 영상 회전 표시 (시계 방향 0·90·180·270)
    var rotation = 0

    /// 화면에 보이는 크기 (화소 비율·회전 반영)
    var displayWidth: Double { rotation % 180 == 0 ? Double(width) * sar : Double(height) }
    var displayHeight: Double { rotation % 180 == 0 ? Double(height) : Double(width) * sar }

    static func probe(_ url: URL) -> SourceMeta {
        var m = SourceMeta()
        var fmt: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&fmt, url.path, nil, nil) == 0, let ctx = fmt else { return m }
        defer { avformat_close_input(&fmt) }
        avformat_find_stream_info(ctx, nil)
        m.bitRate = Double(ctx.pointee.bit_rate)
        let v = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        if v >= 0, let st = ctx.pointee.streams[Int(v)], let par = st.pointee.codecpar {
            m.videoCodec = par.pointee.codec_id.rawValue
            m.width = Int(par.pointee.width)
            m.height = Int(par.pointee.height)
            let sar = par.pointee.sample_aspect_ratio
            if sar.num > 0 && sar.den > 0 { m.sar = Double(sar.num) / Double(sar.den) }
            let r = st.pointee.avg_frame_rate.num > 0 ? st.pointee.avg_frame_rate : st.pointee.r_frame_rate
            if r.den > 0 { m.fps = Double(r.num) / Double(r.den) }
            if let sd = av_packet_side_data_get(par.pointee.coded_side_data, par.pointee.nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX) {
                let angle = av_display_rotation_get(UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: Int32.self))
                if !angle.isNaN { m.rotation = ((Int((-angle).rounded()) % 360) + 360) % 360 }
            }
        }
        m.audioTracks = AudioTrack.list(ctx)
        // 챕터: 구간에 맞게 잘라 결과물에 넣는다 (ffmpeg 에 맡기면 원본 끝까지의 목차가 그대로 붙어
        // MP4 길이가 원본 길이로 보였다 — 2026-12-14 사용자 A.mp4: 11분 영상이 74분)
        let startTime = ctx.pointee.start_time != ienc_nopts() ? Double(ctx.pointee.start_time) / Double(AV_TIME_BASE) : 0
        for i in 0..<Int(ctx.pointee.nb_chapters) {
            guard let ch = ctx.pointee.chapters[i] else { continue }
            let tb = av_q2d(ch.pointee.time_base)
            let start = Double(ch.pointee.start) * tb - startTime
            let end = Double(ch.pointee.end) * tb - startTime
            if end > start { m.chapters.append(Chapter(start: start, end: end, title: FF.tag(ch.pointee.metadata, "title"))) }
        }
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let par = ctx.pointee.streams[i]?.pointee.codecpar, par.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE else { continue }
            let st = ctx.pointee.streams[i]!
            m.subtitles.append(SubtitleTrack(language: FF.tag(st.pointee.metadata, "language"), title: FF.tag(st.pointee.metadata, "title"),
                                             codec: String(cString: avcodec_get_name(par.pointee.codec_id)),
                                             forced: st.pointee.disposition & AV_DISPOSITION_FORCED != 0))
        }
        return m
    }
}

/// 챕터(목차) 하나
struct Chapter: Hashable {
    var start: Double
    var end: Double
    var title: String?
}

/// 결과물의 챕터: 원본 챕터 중 구간과 겹치는 것만, 구간 시작 기준으로 당기고 구간 밖은 잘라서,
/// 그 구간이 결과물에서 시작하는 자리(offset)만큼 민다. 영상 전체를 넣으면 원본 챕터가 그대로 남는다
enum ChapterPlan {
    static func chapters(_ segments: [(clip: Clip, offset: Double)], metas: [URL: SourceMeta]) -> [Chapter] {
        var out: [Chapter] = []
        for (clip, offset) in segments {
            for ch in metas[clip.url]?.chapters ?? [] where ch.end > clip.start + 0.05 && ch.start < clip.end - 0.05 {
                let s = max(ch.start, clip.start) - clip.start + offset
                let e = min(ch.end, clip.end) - clip.start + offset
                if e - s > 0.05 { out.append(Chapter(start: s, end: e, title: ch.title)) }
            }
        }
        return out
    }

    /// ffmetadata 챕터 파일을 써서 입력 인자를 돌려준다 (없으면 nil). shift 는 출력 쪽 -ss 만큼 미리 더할 값
    static func input(_ chapters: [Chapter], shift: Double = 0) -> (args: [String], file: URL)? {
        guard !chapters.isEmpty else { return nil }
        func esc(_ t: String) -> String {
            var r = ""
            for c in t { if "=;#\\\n".contains(c) { r.append("\\") }; r.append(c) }
            return r
        }
        var text = ";FFMETADATA1\n"
        for ch in chapters {
            text += "[CHAPTER]\nTIMEBASE=1/1000\n"
            text += "START=\(Int64(((ch.start + shift) * 1000).rounded()))\nEND=\(Int64(((ch.end + shift) * 1000).rounded()))\n"
            if let t = ch.title { text += "title=\(esc(t))\n" }
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("iEnc-chapters-\(UUID().uuidString).txt")
        guard (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil else { return nil }
        return (["-f", "ffmetadata", "-i", file.path], file)
    }
}

/// 원본의 소리 트랙 하나 (언어·제목·코덱·채널)
struct AudioTrack: Hashable {
    var language: String?
    var title: String?
    var codec: String
    var channels: Int
    var sampleRate = 0
    /// AVCodecID 값 (원본 그대로 복사할 수 있는지 볼 때)
    var codecID: UInt32 = 0
    /// 원본에 기본 트랙 표시가 있는지
    var isDefault = false

    /// "#1 eng · AAC 스테레오" (number 는 1부터)
    func label(_ number: Int) -> String {
        var head = "#\(number)"
        if let language, language != "und" { head += " " + language }
        if let title { head += " " + title }
        let ch = switch channels { case 1: "모노"; case 2: "스테레오"; case 6: "5.1"; case 8: "7.1"; default: "\(channels)채널" }
        return "\(head) · \(codec.uppercased()) \(ch)"
    }

    /// 짧게: "eng" 또는 "#1"
    func short(_ number: Int) -> String {
        if let language, language != "und" { return language }
        return "#\(number)"
    }

    static func list(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> [AudioTrack] {
        var out: [AudioTrack] = []
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let st = ctx.pointee.streams[i], let par = st.pointee.codecpar, par.pointee.codec_type == AVMEDIA_TYPE_AUDIO else { continue }
            out.append(AudioTrack(language: FF.tag(st.pointee.metadata, "language"), title: FF.tag(st.pointee.metadata, "title"),
                                  codec: String(cString: avcodec_get_name(par.pointee.codec_id)),
                                  channels: Int(par.pointee.ch_layout.nb_channels),
                                  sampleRate: Int(par.pointee.sample_rate),
                                  codecID: par.pointee.codec_id.rawValue,
                                  isDefault: st.pointee.disposition & AV_DISPOSITION_DEFAULT != 0))
        }
        return out
    }
}

/// 원본의 자막 트랙 하나
struct SubtitleTrack: Hashable {
    var language: String?
    var title: String?
    var codec: String
    var forced = false

    /// 그림 자막(블루레이 PGS · DVD VobSub 등)은 글자로 꺼낼 수 없다
    var isText: Bool { ["subrip", "ass", "ssa", "mov_text", "webvtt", "text", "srt", "sami", "microdvd", "subviewer"].contains(codec) }

    /// "#1 eng S&S · ASS (강제)" (number 는 1부터)
    func label(_ number: Int) -> String {
        var head = "#\(number)"
        if let language, language != "und" { head += " " + language }
        if let title { head += " " + title }
        let kind = switch codec { case "subrip": "SRT"; case "hdmv_pgs_subtitle": "PGS 그림"; case "dvd_subtitle": "VobSub 그림"; default: codec.uppercased() }
        return "\(head) · \(kind)" + (forced ? " (강제)" : "")
    }

    /// 같은 언어 자막이 여럿인 일이 흔해서(대사·노래 가사 등) 번호를 늘 붙인다: "#2 eng"
    func short(_ number: Int) -> String {
        if let language, language != "und" { return "#\(number) \(language)" }
        return "#\(number)"
    }
}

/// "원본 그대로"(다시 압축 안 함)가 되는지: 그 파일 형식이 원본 코덱을 담을 수 있는지, 한 파일로 이어 붙일 수 있는지.
/// 형식별로 담을 수 있는 코덱은 표를 따로 두지 않고 libavformat 에 묻는다 (avformat_query_codec)
enum CopyCheck {
    /// 사람이 읽는 코덱 이름 (안내 문구용)
    static func codecName(_ id: UInt32) -> String {
        let raw = String(cString: avcodec_get_name(AVCodecID(rawValue: id)))
        if raw.hasPrefix("pcm_") { return "PCM" }
        let names = ["h264": "H.264", "hevc": "HEVC", "mpeg2video": "MPEG-2", "mpeg1video": "MPEG-1", "mpeg4": "MPEG-4",
                     "wmv1": "WMV", "wmv2": "WMV", "wmv3": "WMV", "vc1": "VC-1", "rv10": "RealVideo", "rv20": "RealVideo",
                     "rv30": "RealVideo", "rv40": "RealVideo", "flv1": "Flash 영상", "msmpeg4v2": "MS-MPEG4", "msmpeg4v3": "DivX 3",
                     "wmav1": "WMA", "wmav2": "WMA", "cook": "RealAudio", "mp2": "MP2", "dts": "DTS", "truehd": "TrueHD",
                     "vorbis": "Vorbis", "opus": "Opus", "flac": "FLAC", "vp8": "VP8", "vp9": "VP9", "av1": "AV1", "prores": "ProRes"]
        return names[raw] ?? raw.uppercased()
    }

    /// MP4·MOV 에 원본 그대로 넣어도 맥·아이폰(QuickTime·AVFoundation)에서 재생되는 코덱.
    /// ffmpeg 는 WMV 를 MOV 에, PCM·MPEG-2 를 MP4 에도 넣어 주지만 그 파일은 애플 기기에서 안 열린다 (2026-11-27 시험) → 막는다
    static let playable: [EncodeSettings.Container: Set<String>] = [
        .mp4: ["h264", "hevc", "av1", "vp9", "mpeg4", "aac", "mp3", "ac3", "eac3", "alac", "flac", "opus"],
        .mov: ["h264", "hevc", "prores", "mjpeg", "mpeg4", "dvvideo", "aac", "mp3", "ac3", "eac3", "alac"],
    ]

    /// 파일 형식이 그 코덱을 담을 수 있나. MKV 는 ffmpeg(libavformat)가 담을 수 있으면 되고(모르면 된다고 봄),
    /// MP4·MOV 는 거기에 더해 애플 기기에서 재생되는 코덱이어야 한다 (PCM 은 MOV 만)
    static func fits(_ id: UInt32, in container: EncodeSettings.Container) -> Bool {
        guard id != 0 else { return true }
        let name = switch container { case .mp4: "mp4"; case .mov: "mov"; case .mkv: "matroska" }
        if let fmt = av_guess_format(name, nil, nil), avformat_query_codec(fmt, AVCodecID(rawValue: id), 0) == 0 { return false }
        guard let list = playable[container] else { return true }
        let codec = String(cString: avcodec_get_name(AVCodecID(rawValue: id)))
        return list.contains(codec) || (container == .mov && codec.hasPrefix("pcm_"))
    }

    /// 이 설정으로 복사할 코덱들 (영상 원본 그대로면 영상, 소리 원본 그대로면 고른 소리 트랙)
    static func copiedCodecs(clips: [Clip], settings e: EncodeSettings, metas: [URL: SourceMeta]) -> [UInt32] {
        var ids: [UInt32] = []
        for c in clips {
            guard let m = metas[c.url] else { continue }
            if e.videoCodec == .copy { ids.append(m.videoCodec) }
            // 한 파일로 다시 압축할 땐 소리도 늘 AAC 로 다시 압축한다
            let audioCopied = e.audioCodec == .copy && !(e.grouping == .joined && e.videoCodec != .copy)
            if audioCopied {
                ids += EncodePlan.audioTracks(c, meta: m, settings: e).map { m.audioTracks[$0].codecID }
            }
        }
        var seen = Set<UInt32>()
        return ids.filter { $0 != 0 && seen.insert($0).inserted }
    }

    /// 그 형식에 담을 수 없는 코덱 이름들 (없으면 빈 배열)
    static func misfits(_ container: EncodeSettings.Container, clips: [Clip], settings e: EncodeSettings, metas: [URL: SourceMeta]) -> [String] {
        copiedCodecs(clips: clips, settings: e, metas: metas).filter { !fits($0, in: container) }.map(codecName)
    }

    /// 원본 그대로 한 파일로 이어 붙일 수 없는 까닭 (되면 nil). 이어 붙이기(concat)는 첫 파일의 형식으로 끝까지 읽어서
    /// 영상 코덱·해상도·프레임률, 넣을 소리 트랙의 코덱·샘플레이트·채널이 모두 같아야 한다
    static func joinProblem(clips: [Clip], settings e: EncodeSettings, metas: [URL: SourceMeta]) -> String? {
        guard let first = clips.first, let a = metas[first.url] else { return nil }
        let tracks = EncodePlan.audioTracks(first, meta: a, settings: e)
        for c in clips.dropFirst() where c.url != first.url {
            guard let b = metas[c.url] else { continue }
            if a.videoCodec != b.videoCodec { return "구간마다 영상 코덱이 달라(\(codecName(a.videoCodec))·\(codecName(b.videoCodec))) 원본 그대로 이어 붙일 수 없습니다" }
            if a.width != b.width || a.height != b.height { return "구간마다 해상도가 달라(\(a.width)×\(a.height)·\(b.width)×\(b.height)) 원본 그대로 이어 붙일 수 없습니다" }
            if abs(a.fps - b.fps) > 0.01 { return String(format: "구간마다 프레임률이 달라(%.3g·%.3g) 원본 그대로 이어 붙일 수 없습니다", a.fps, b.fps) }
            for k in tracks {
                guard k < b.audioTracks.count else { return "구간마다 소리 트랙 수가 달라 원본 그대로 이어 붙일 수 없습니다" }
                let x = a.audioTracks[k], y = b.audioTracks[k]
                if x.codecID != y.codecID || x.sampleRate != y.sampleRate || x.channels != y.channels {
                    return "구간마다 소리 형식이 달라 원본 그대로 이어 붙일 수 없습니다"
                }
            }
        }
        return nil
    }

    /// 지금 설정으로 변환할 수 없는 까닭 (되면 nil): 변환 단추 위에 보이고 변환을 막는다
    static func blocking(clips: [Clip], settings e: EncodeSettings, metas: [URL: SourceMeta]) -> String? {
        if e.videoCodec == .copy && e.grouping == .joined, let p = joinProblem(clips: clips, settings: e, metas: metas) {
            return p + ". 구간마다 파일 하나로 하거나 다시 압축하세요."
        }
        let bad = misfits(e.container, clips: clips, settings: e, metas: metas)
        if !bad.isEmpty {
            let ok = EncodeSettings.Container.allCases.filter { misfits($0, clips: clips, settings: e, metas: metas).isEmpty }.map(\.rawValue)
            return "\(bad.joined(separator: "·")) 는 \(e.container.rawValue) 에 원본 그대로 담을 수 없습니다" + (ok.isEmpty ? ". 다시 압축하세요." : ". \(ok.joined(separator: "·")) 로 바꾸세요.")
        }
        return nil
    }
}

/// 설정 + 구간 → ffmpeg 명령 (만들 파일마다 하나)
enum EncodePlan {
    /// 앱 설정의 CPU 사용량 (1 = 전부, 0.5 = 절반…): 영상 풀기·필터·소프트웨어 인코더(x264·x265)의 스레드 수.
    /// 실행 우선순위(QoS)는 건드리지 않는다 — 낮추면 효율 코어로 밀려 4배 넘게 느려졌다.
    /// 하드웨어 인코딩은 미디어 엔진이 해서 이 값과 거의 상관없다
    static var cpuLimit: Double {
        let v = UserDefaults.standard.double(forKey: "cpuLimit")
        return v > 0 ? v : 1
    }

    static var threadCount: Int {
        max(1, Int((Double(ProcessInfo.processInfo.activeProcessorCount) * cpuLimit).rounded()))
    }

    static func threadArgs() -> [String] {
        guard cpuLimit < 1 else { return [] }
        let n = threadCount
        return ["-threads", "\(n)", "-filter_threads", "\(n)", "-filter_complex_threads", "\(n)"]
    }

    /// 쓸 ffmpeg: 소프트웨어 인코더면 GPL 빌드(ffmpeg-gpl), 아니면 LGPL 빌드
    static func ffmpeg(for e: EncodeSettings) -> URL? {
        e.videoCodec.isSoftware ? softwareFFmpeg : Bundle.main.url(forAuxiliaryExecutable: "ffmpeg")
    }

    /// x264·x265 가 든 ffmpeg (Homebrew 정적 라이브러리로 빌드해 macOS 27 이상에서만)
    static var softwareFFmpeg: URL? {
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)) else { return nil }
        return Bundle.main.url(forAuxiliaryExecutable: "ffmpeg-gpl")
    }

    static func pixelFormat(_ e: EncodeSettings) -> String {
        guard e.tenBit && e.videoCodec.isHEVC else { return "yuv420p" }
        return e.videoCodec == .x265 ? "yuv420p10le" : "p010le"
    }

    struct Output {
        var url: URL
        var args: [String]
        /// 이 파일의 길이 (진행률 계산)
        var duration: Double
        var notes: [String] = []
        /// 끝나면 지울 임시 파일 (구간 목록 등)
        var temp: [URL] = []
        /// 만드는 동안의 이름 (이름.mp4.part). 다 만들면 url 로 바꾼다
        var part: URL { EncodePlan.partURL(url) }
    }

    static func partURL(_ url: URL) -> URL { url.appendingPathExtension("part") }

    /// ffmpeg 출력 인자: .part 로 쓰게 하고, 확장자로 형식을 못 알아보니 형식을 직접 준다
    static func partArgs(_ url: URL) -> [String] {
        let format: String? = switch url.pathExtension.lowercased() {
        case "mp4", "m4v": "mp4"
        case "mov": "mov"
        case "mkv": "matroska"
        default: nil
        }
        return (format.map { ["-f", $0] } ?? []) + [partURL(url).path]
    }

    /// 화질·크기에 관계된 영상 인코더 인자 (변환과 크기 어림에 같이 쓴다)
    static func videoCodecArgs(_ e: EncodeSettings) -> [String] {
        var a: [String] = []
        switch e.videoCodec {
        case .copy: return ["-c:v", "copy"]
        case .hevc:
            a = ["-c:v", "hevc_videotoolbox", "-tag:v", "hvc1"]
            if e.tenBit { a += ["-profile:v", "main10"] }
            // 기본(화질 우선)은 느리다. 속도 우선이면 1080p 에서 약 1.8배 빠르고 화질 차이는 PSNR 0.2dB 정도
            if e.hwPriority == .speed { a += ["-prio_speed", "1"] }
        case .h264:
            a = ["-c:v", "h264_videotoolbox", "-profile:v", "high"]
        case .x264, .x265:
            let pool = cpuLimit < 1 ? threadCount : 0
            if e.videoCodec == .x264 {
                a = ["-c:v", "libx264", "-preset", e.preset.x26x]
                if pool > 0 { a += ["-threads", "\(pool)"] }
            } else {
                a = ["-c:v", "libx265", "-preset", e.preset.x26x, "-tag:v", "hvc1",
                     "-x265-params", "log-level=error" + (pool > 0 ? ":pools=\(pool)" : "")]
            }
            a += e.rateMode == .quality ? ["-crf", String(format: "%.0f", e.crf)] : ["-b:v", String(format: "%.0fk", e.bitrate * 1000)]
            return a
        }
        if e.rateMode == .quality {
            a += ["-q:v", "\(Int(e.quality))"]
        } else {
            a += ["-b:v", String(format: "%.0fk", e.bitrate * 1000)]
        }
        return a
    }

    static func audioCodecArgs(_ e: EncodeSettings) -> [String] {
        switch e.audioCodec {
        case .none: return ["-an"]
        case .copy: return ["-c:a", "copy"]
        case .aac:
            var a = ["-c:a", "aac", "-b:a", "\(e.audioBitrate)k"]
            if e.channels == .stereo { a += ["-ac", "2"] } else if e.channels == .mono { a += ["-ac", "1"] }
            return a
        }
    }

    static func ext(_ e: EncodeSettings) -> String { e.container.rawValue.lowercased() }

    static func containerArgs(_ e: EncodeSettings) -> [String] {
        var a: [String] = []
        if e.container != .mkv { a += ["-movflags", "+faststart"] }
        if !e.keepMetadata { a += ["-map_metadata", "-1"] }
        // 자막은 아직 넣지 않는다 (2.0 예정). ffmpeg 에 맡기면 구간 자른 자막 시각이 수 초 어긋났다 (2026-11-27 시험)
        a += ["-sn"]
        return a
    }

    /// 구간에 넣을 원본 소리 트랙 번호들 (0부터). 소리 "없음"이면 빈 배열
    static func audioTracks(_ clip: Clip, meta: SourceMeta, settings e: EncodeSettings) -> [Int] {
        guard e.audioCodec != .none else { return [] }
        let n = meta.audioTracks.count
        return clip.audioTracks.map { $0.filter { $0 < n } } ?? Array(0..<n)
    }

    /// 소리 트랙이 여럿이면 첫 트랙만 기본(default) 표시
    static func dispositionArgs(count: Int) -> [String] {
        guard count > 1 else { return [] }
        return (0..<count).flatMap { ["-disposition:a:\($0)", $0 == 0 ? "default" : "0"] }
    }

    /// 짝수로 (영상 인코더는 홀수 크기를 못 받는다)
    static func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }

    /// 구간 하나의 영상 필터 (구간마다 파일 하나일 때)
    static func videoFilter(_ e: EncodeSettings, meta: SourceMeta, all: [SourceMeta]) -> String? {
        var f: [String] = []
        switch e.deinterlace {
        case .auto: f.append("bwdif=mode=send_frame:deint=interlaced")  // 인터레이스 표시가 있는 프레임만
        case .on: f.append("bwdif=mode=send_frame:deint=all")
        case .off: break
        }
        let targetH: Int? = switch e.resolution {
        case .source: nil
        case .largest: all.map(\.height).max()
        case .smallest: all.map(\.height).filter { $0 > 0 }.min()
        default: e.resolution.rawValue
        }
        if let h = targetH, h != meta.height { f.append("scale=-2:\(h)") }
        if e.frameRate != .source { f.append("fps=\(e.frameRate.rawValue)") }
        f.append("format=" + pixelFormat(e))
        return f.joined(separator: ",")
    }

    /// 한 파일로 합칠 때 출력 화면 크기. 가로세로 비율은 타임라인 첫 구간을 따르고(세로 폰 영상이 섞여도 첫 구간이 가로면 가로),
    /// 크기는 해상도 설정으로: 원본·가장 큰 것 = 가장 큰 화면 넓이, 가장 작은 것 = 가장 작은 넓이, 1080p 등 = 짧은 변
    static func joinedSize(_ e: EncodeSettings, metas: [SourceMeta]) -> (Int, Int) {
        let valid = metas.filter { $0.height > 0 }
        guard let first = valid.first else { return (1280, 720) }
        let aspect = first.displayWidth / first.displayHeight
        let areas = valid.map { $0.displayWidth * $0.displayHeight }
        func fromArea(_ area: Double) -> (Int, Int) {
            let w = (area * aspect).squareRoot()
            return (even(w), even(w / aspect))
        }
        switch e.resolution {
        case .smallest: return fromArea(areas.min()!)
        case .source, .largest: return fromArea(areas.max()!)
        default:
            let short = Double(e.resolution.rawValue)
            return aspect >= 1 ? (even(short * aspect), even(short)) : (even(short), even(short / aspect))
        }
    }

    /// 출력 파일 이름: 설정의 규칙 + 겹치면 " (2)"
    static func outputURL(folder: URL, name: String, ext: String, taken: inout Set<String>) -> URL {
        var base = name.replacingOccurrences(of: "/", with: "-")
        if base.isEmpty { base = "iEnc" }
        var n = 1
        while true {
            let candidate = n == 1 ? base : "\(base) (\(n))"
            let url = folder.appendingPathComponent(candidate).appendingPathExtension(ext)
            // 다른 프로젝트가 만드는 중인 같은 이름(.part)도 피한다
            if !taken.contains(url.path) && !FileManager.default.fileExists(atPath: url.path)
                && !FileManager.default.fileExists(atPath: partURL(url).path) {
                taken.insert(url.path)
                return url
            }
            n += 1
        }
    }

    static func make(clips: [Clip], settings e: EncodeSettings, metas: [URL: SourceMeta], folder: (URL) -> URL, template: String) -> [Output] {
        var taken = Set<String>()
        let all = clips.compactMap { metas[$0.url] }
        if e.grouping == .perClip {
            return clips.enumerated().map { i, clip in
                let meta = metas[clip.url] ?? SourceMeta()
                let name = FileNameTemplate.render(template, name: clip.url.deletingPathExtension().lastPathComponent, number: i + 1, start: clip.start)
                let out = outputURL(folder: folder(clip.url), name: name, ext: ext(e), taken: &taken)
                return perClip(clip, meta: meta, all: all, settings: e, output: out)
            }
        }
        guard let first = clips.first else { return [] }
        let name = FileNameTemplate.render(template, name: first.url.deletingPathExtension().lastPathComponent, number: 1, start: first.start)
        let out = outputURL(folder: folder(first.url), name: name, ext: ext(e), taken: &taken)
        if e.videoCodec == .copy { return [joinedCopy(clips, metas: metas, settings: e, output: out)] }
        return [joined(clips, metas: metas, settings: e, output: out)]
    }

    static func perClip(_ clip: Clip, meta: SourceMeta, all: [SourceMeta], settings e: EncodeSettings, output: URL) -> Output {
        var notes: [String] = []
        // 영상은 다시 압축하고 소리만 그대로 복사하면, 입력 쪽 탐색(-ss)이 복사하는 소리를 앞 키프레임부터 가져와
        // 앞에 몇 초가 더 붙는다 → 조금 앞에서 입력 탐색하고 나머지는 출력 쪽 -ss 로 정확히 잘라 낸다
        let tracks = audioTracks(clip, meta: meta, settings: e)
        let mixedCopy = e.videoCodec != .copy && e.audioCodec == .copy && !tracks.isEmpty
        let pre = mixedCopy ? min(clip.start, 3) : 0
        var a = ["-hide_banner", "-nostdin", "-y"] + threadArgs() + [
                 "-ss", String(format: "%.3f", clip.start - pre)]
        if !mixedCopy { a += ["-t", String(format: "%.3f", clip.length)] }
        a += ["-i", clip.url.path]
        // 챕터: 구간 안쪽만. 출력 -ss(pre)는 ffmpeg 가 챕터에서도 빼므로 미리 더해 둔다
        let chapter = ChapterPlan.input(ChapterPlan.chapters([(clip: clip, offset: 0)], metas: [clip.url: meta]), shift: pre)
        if let chapter { a += chapter.args }
        if mixedCopy { a += ["-ss", String(format: "%.3f", pre), "-t", String(format: "%.3f", clip.length)] }
        a += ["-map_chapters", chapter == nil ? "-1" : "1"]
        a += ["-map", "0:v:0"]
        for k in tracks { a += ["-map", "0:a:\(k)"] }
        if e.videoCodec != .copy, let vf = videoFilter(e, meta: meta, all: all) { a += ["-vf", vf] }
        a += videoCodecArgs(e)
        if e.audioCodec == .aac && !tracks.isEmpty {
            var af: [String] = []
            if clip.gain != 0 { af.append(String(format: "volume=%.1fdB", clip.gain)) }
            if e.normalizeLoudness { af.append("loudnorm=I=-16:TP=-1.5:LRA=11") }
            if !af.isEmpty { a += ["-af", af.joined(separator: ",")] }
        } else if e.audioCodec == .copy && clip.gain != 0 {
            notes.append("소리 '원본 그대로' 라 구간 음량(\(String(format: "%+.1f", clip.gain)) dB)은 적용하지 않았습니다")
        }
        a += tracks.isEmpty ? ["-an"] : audioCodecArgs(e) + dispositionArgs(count: tracks.count)
        a += containerArgs(e)
        a += ["-progress", "pipe:1", "-nostats", "-loglevel", "error"] + partArgs(output)
        return Output(url: output, args: a, duration: clip.length, notes: notes, temp: chapter.map { [$0.file] } ?? [])
    }

    /// 다시 압축해 한 파일로: 구간마다 크기·비율·프레임률을 맞춘 뒤 concat 필터로 잇는다
    static func joined(_ clips: [Clip], metas: [URL: SourceMeta], settings e: EncodeSettings, output: URL) -> Output {
        let (w, h) = joinedSize(e, metas: clips.compactMap { metas[$0.url] })
        let fpsList = clips.compactMap { metas[$0.url]?.fps }.filter { $0 > 0 }
        let fps: Double = e.frameRate != .source ? e.frameRate.rawValue : (fpsList.max() ?? 30)
        // 소리 트랙 수 = 구간들 중 가장 많이 고른 수. 트랙이 모자란 구간은 그 자리를 무음으로 채운다
        let trackLists = clips.map { audioTracks($0, meta: metas[$0.url] ?? SourceMeta(), settings: e) }
        let trackCount = trackLists.map(\.count).max() ?? 0
        let withAudio = trackCount > 0
        let channels = e.channels == .mono ? "mono" : "stereo"
        var a = ["-hide_banner", "-nostdin", "-y"] + threadArgs()
        // 합칠 땐 ffmpeg 자동 회전이 필터 그래프에 안 들어가서, 끄고 직접 돌린다
        for c in clips {
            a += ["-noautorotate", "-ss", String(format: "%.3f", c.start), "-t", String(format: "%.3f", c.length), "-i", c.url.path]
        }
        // 챕터: 구간마다 잘라, 그 구간이 결과물에서 시작하는 자리(겹치는 전환 효과 반영)만큼 밀어 이어 붙인다
        var offsets: [Double] = []
        var at = 0.0
        for (k, c) in clips.enumerated() {
            if k > 0 { at -= joinedOverlap(clips[k - 1], c) }
            offsets.append(at)
            at += c.length
        }
        let chapter = ChapterPlan.input(ChapterPlan.chapters(zip(clips, offsets).map { (clip: $0.0, offset: $0.1) }, metas: metas))
        if let chapter { a += chapter.args }
        a += ["-map_chapters", chapter == nil ? "-1" : "\(clips.count)"]
        var graph: [String] = []
        for (i, c) in clips.enumerated() {
            let meta = metas[c.url] ?? SourceMeta()
            var v: [String] = []
            switch e.deinterlace {
            case .auto: v.append("bwdif=mode=send_frame:deint=interlaced")
            case .on: v.append("bwdif=mode=send_frame:deint=all")
            case .off: break
            }
            switch meta.rotation {
            case 90: v.append("transpose=clock")
            case 180: v.append("hflip,vflip")
            case 270: v.append("transpose=cclock")
            default: break
            }
            if abs(meta.sar - 1) > 0.001 { v.append("scale=trunc(iw*sar/2)*2:ih") }
            v.append("setsar=1")
            if e.fit == .letterbox {
                v.append("scale=\(w):\(h):force_original_aspect_ratio=decrease")
                v.append("pad=\(w):\(h):(ow-iw)/2:(oh-ih)/2")
            } else {
                v.append("scale=\(w):\(h):force_original_aspect_ratio=increase")
                v.append("crop=\(w):\(h)")
            }
            v.append("setsar=1")
            v.append(String(format: "fps=%.3f", fps))
            v.append("format=" + pixelFormat(e))
            // 구간 경계 효과: 검게 전환(앞 구간 끝에서 어둡게, 뒤 구간 처음에서 밝게). 겹치는 효과(xfade)는 아래에서 잇는다
            let len = c.length
            let before = i > 0 ? clips[i - 1].transition : Transition()   // 이 구간 앞 경계
            let after = i < clips.count - 1 ? c.transition : Transition()   // 이 구간 뒤 경계
            v.insert("setpts=PTS-STARTPTS", at: 0)
            if before.video == .black { v.append(String(format: "fade=t=in:st=0:d=%.3f", min(before.videoDuration, len / 2))) }
            if after.video == .black { let d = min(after.videoDuration, len / 2); v.append(String(format: "fade=t=out:st=%.3f:d=%.3f", len - d, d)) }
            graph.append("[\(i):v:0]\(v.joined(separator: ","))[v\(i)]")
            for j in 0..<trackCount {
                var af = ["asetpts=PTS-STARTPTS", "aresample=48000", "aformat=sample_fmts=fltp:channel_layouts=\(channels)"]
                if c.gain != 0 { af.append(String(format: "volume=%.1fdB", c.gain)) }
                // 소리 경계: 소리 디졸브(앞 끝에서 0까지, 뒤 처음에 0부터) · 아니면 25ms 짧게 줄였다 키워 "틱" 잡음을 없앤다
                // (겹쳐 바꾸는 경계는 acrossfade 가 한다)
                func edge(_ t: Transition) -> Double? {
                    if t.overlap > 0 { return nil }
                    if t.audio == .dip { return min(t.audioDuration, len / 2) }
                    return e.smoothCuts ? 0.025 : nil
                }
                if i > 0, let d = edge(before) { af.append(String(format: "afade=t=in:st=0:d=%.3f", d)) }
                if i < clips.count - 1, let d = edge(after) { af.append(String(format: "afade=t=out:st=%.3f:d=%.3f", max(0, len - d), d)) }
                if j < trackLists[i].count {
                    graph.append("[\(i):a:\(trackLists[i][j])]\(af.joined(separator: ","))[a\(i)_\(j)]")
                } else {
                    // 소리 없는(또는 트랙이 모자란) 구간은 그 길이만큼 무음
                    graph.append("anullsrc=r=48000:cl=\(channels),atrim=duration=\(String(format: "%.3f", len))[a\(i)_\(j)]")
                }
            }
        }
        // 잇기: 겹치는 효과가 없으면 한 번에 concat, 있으면 경계마다 차례로 (겹치면 xfade + acrossfade, 아니면 둘만 concat)
        if !clips.dropLast().contains(where: { $0.transition.overlap > 0 }) {
            let inputs = clips.indices.map { i in "[v\(i)]" + (0..<trackCount).map { "[a\(i)_\($0)]" }.joined() }.joined()
            graph.append("\(inputs)concat=n=\(clips.count):v=1:a=\(trackCount)[v]" + (0..<trackCount).map { "[a\($0)]" }.joined())
        } else {
            var vLabel = "[v0]"
            var aLabels = (0..<trackCount).map { "[a0_\($0)]" }
            var acc = clips[0].length
            for k in 1..<clips.count {
                let t = clips[k - 1].transition
                let o = joinedOverlap(clips[k - 1], clips[k])
                let last = k == clips.count - 1
                let vOut = last ? "[v]" : "[vx\(k)]"
                let aOut = (0..<trackCount).map { last ? "[a\($0)]" : "[ax\(k)_\($0)]" }
                if o > 0 {
                    graph.append(vLabel + "[v\(k)]" + String(format: "xfade=transition=%@:duration=%.3f:offset=%.3f", t.video.rawValue, o, max(0, acc - o)) + vOut)
                    for j in 0..<trackCount {
                        graph.append(aLabels[j] + "[a\(k)_\(j)]" + String(format: "acrossfade=d=%.3f:c1=tri:c2=tri", o) + aOut[j])
                    }
                    acc += clips[k].length - o
                } else {
                    let inputs = vLabel + aLabels.joined() + "[v\(k)]" + (0..<trackCount).map { "[a\(k)_\($0)]" }.joined()
                    graph.append("\(inputs)concat=n=2:v=1:a=\(trackCount)\(vOut)" + aOut.joined())
                    acc += clips[k].length
                }
                vLabel = vOut
                aLabels = aOut
            }
        }
        var audioLabels = (0..<trackCount).map { "[a\($0)]" }
        if e.normalizeLoudness {
            for j in 0..<trackCount { graph.append("[a\(j)]loudnorm=I=-16:TP=-1.5:LRA=11[an\(j)]") }
            audioLabels = (0..<trackCount).map { "[an\($0)]" }
        }
        a += ["-filter_complex", graph.joined(separator: ";"), "-map", "[v]"]
        for label in audioLabels { a += ["-map", label] }
        a += videoCodecArgs(e)
        if withAudio {
            // 합칠 땐 소리를 늘 다시 압축 (구간마다 형식이 다를 수 있어서)
            a += ["-c:a", "aac", "-b:a", "\(e.audioBitrate)k"]
            // 필터를 거친 소리엔 언어 표시가 없어서, 그 자리 트랙을 처음 가진 구간의 언어를 붙인다
            for j in 0..<trackCount {
                if let i = trackLists.firstIndex(where: { $0.count > j }),
                   let lang = metas[clips[i].url]?.audioTracks[trackLists[i][j]].language {
                    a += ["-metadata:s:a:\(j)", "language=\(lang)"]
                }
            }
            a += dispositionArgs(count: trackCount)
        }
        a += containerArgs(e)
        a += ["-progress", "pipe:1", "-nostats", "-loglevel", "error"] + partArgs(output)
        var notes: [String] = []
        if e.audioCodec == .copy { notes.append("한 파일로 합칠 땐 소리를 AAC 로 다시 압축합니다") }
        return Output(url: output, args: a, duration: joinedLength(clips), notes: notes, temp: chapter.map { [$0.file] } ?? [])
    }

    /// 경계에서 실제로 겹칠 길이: 효과 길이를 앞뒤 구간 길이의 90% 안으로
    static func joinedOverlap(_ a: Clip, _ b: Clip) -> Double {
        let o = a.transition.overlap
        return o > 0 ? min(o, a.length * 0.9, b.length * 0.9) : 0
    }

    /// 한 파일로 합친 결과 길이 (겹치는 전환 효과만큼 짧다)
    static func joinedLength(_ clips: [Clip]) -> Double {
        var total = clips.reduce(0) { $0 + $1.length }
        for k in clips.indices.dropFirst() { total -= joinedOverlap(clips[k - 1], clips[k]) }
        return total
    }

    /// 전환 효과 미리보기: 경계 앞 구간의 끝 10초 + 뒤 구간의 처음 10초를 지금 설정 그대로, 작게(720p 하드웨어 HEVC) 한 파일로
    static func transitionPreview(_ a: Clip, _ b: Clip, metas: [URL: SourceMeta], settings: EncodeSettings, output: URL) -> Output {
        var x = a, y = b
        x.start = max(a.start, a.end - 10)
        y.end = min(b.end, b.start + 10)
        var e = settings
        if e.videoCodec == .copy || e.videoCodec.isSoftware { e.videoCodec = .hevc }
        e.rateMode = .quality
        e.quality = 55
        e.resolution = .p720
        e.tenBit = false
        e.container = .mp4
        e.grouping = .joined
        e.audioCodec = .aac
        return joined([x, y], metas: metas, settings: e, output: output)
    }

    /// 원본 그대로 한 파일로: concat 디먹서 (같은 형식 영상끼리만 됨, 구간 시작은 키프레임에 맞춰짐)
    static func joinedCopy(_ clips: [Clip], metas: [URL: SourceMeta], settings e: EncodeSettings, output: URL) -> Output {
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("iEnc-concat-\(UUID().uuidString).txt")
        let text = clips.map { c in
            "file '\(c.url.path.replacingOccurrences(of: "'", with: "'\\''"))'\ninpoint \(String(format: "%.3f", c.start))\noutpoint \(String(format: "%.3f", c.end))"
        }.joined(separator: "\n")
        try? text.write(to: list, atomically: true, encoding: .utf8)
        var a = ["-hide_banner", "-nostdin", "-y"] + threadArgs() + ["-f", "concat", "-safe", "0", "-i", list.path]
        // 챕터: 구간마다 잘라 이어 붙인 자리만큼 밀어서 (원본 그대로는 키프레임 때문에 시작이 조금 당겨질 수 있다)
        var offsets: [Double] = []
        var at = 0.0
        for c in clips { offsets.append(at); at += c.length }
        let chapter = ChapterPlan.input(ChapterPlan.chapters(zip(clips, offsets).map { (clip: $0.0, offset: $0.1) }, metas: metas))
        if let chapter { a += chapter.args }
        a += ["-map_chapters", chapter == nil ? "-1" : "1", "-map", "0:v:0"]
        // 이어 붙인 입력의 스트림은 첫 파일을 따른다 → 소리 트랙도 첫 구간의 선택대로
        let tracks = clips.first.map { audioTracks($0, meta: metas[$0.url] ?? SourceMeta(), settings: e) } ?? []
        for k in tracks { a += ["-map", "0:a:\(k)"] }
        a += ["-c:v", "copy"]
        a += tracks.isEmpty ? ["-an"] : (e.audioCodec == .copy ? ["-c:a", "copy"] : audioCodecArgs(e)) + dispositionArgs(count: tracks.count)
        a += containerArgs(e)
        a += ["-progress", "pipe:1", "-nostats", "-loglevel", "error"] + partArgs(output)
        var notes = ["원본 그대로 합치기는 같은 코덱·해상도 영상끼리만 됩니다"]
        if Set(clips.map { $0.audioTracks }).count > 1 { notes.append("원본 그대로 합치기는 소리 트랙을 첫 구간의 선택대로 넣습니다") }
        if clips.contains(where: { $0.gain != 0 }) && e.audioCodec == .copy { notes.append("소리 '원본 그대로' 라 구간 음량은 적용하지 않았습니다") }
        return Output(url: output, args: a, duration: clips.reduce(0) { $0 + $1.length }, notes: notes, temp: [list] + (chapter.map { [$0.file] } ?? []))
    }
}

/// 변환 실행: 만들 파일을 차례로 ffmpeg 로 만들며 진행률·시간·크기를 알린다. 취소하면 만들던 파일은 지운다
@Observable
final class EncodeJob {
    /// waiting = 다른 프로젝트의 변환이 끝나길 기다림 (하드웨어 인코더가 하나라 겹치면 둘 다 느려서 줄을 세운다)
    enum State: Equatable { case waiting, running, finished, cancelled, failed(String) }

    let outputs: [EncodePlan.Output]
    let totalDuration: Double
    let ffmpeg: URL?
    /// 변환 도중에도 켜고 끌 수 있는 백그라운드 모드 (PRIO_DARWIN_BG): 효율 코어로만 돌고 디스크 읽기도 양보.
    /// 다른 작업이 거의 안 느려지는 대신 변환은 15~20배 느려진다
    var lowPriority = false {
        didSet { applyPriority() }
    }
    /// 잠시 멈춤 (SIGSTOP / SIGCONT)
    var paused = false {
        didSet {
            guard let pid = process?.processIdentifier, process?.isRunning == true, paused != oldValue else { return }
            kill(pid, paused ? SIGSTOP : SIGCONT)
            if paused { pausedAt = Date() } else if let at = pausedAt { pausedTotal += Date().timeIntervalSince(at); pausedAt = nil }
        }
    }
    private var pausedAt: Date?
    private var pausedTotal = 0.0
    var state = State.running {
        didSet { if oldValue == .running && state != .running { onEnd?() } }
    }
    /// 변환이 끝나면(완료·취소·실패) 부른다 — 기다리던 다음 프로젝트를 시작할 때
    @ObservationIgnored var onEnd: (() -> Void)?
    /// 0~1
    var progress = 0.0
    var fileIndex = 0
    var elapsed = 0.0
    var remaining: Double?
    /// 지금까지 만든 크기 (끝난 파일 + 만드는 중인 파일)
    var bytes: Int64 = 0
    var estimatedBytes: Int64?
    var notes: [String]
    var speed = ""

    private var process: Process?
    private var doneDuration = 0.0
    private var doneBytes: Int64 = 0
    private var started = Date()
    private var timer: Timer?

    init(outputs: [EncodePlan.Output], ffmpeg: URL?) {
        self.outputs = outputs
        self.ffmpeg = ffmpeg
        totalDuration = outputs.reduce(0) { $0 + $1.duration }
        notes = Array(Set(outputs.flatMap(\.notes))).sorted()
    }

    var producedFiles: [URL] { Array(outputs.prefix(state == .finished ? outputs.count : fileIndex).map(\.url)) }

    func start() {
        state = .running
        started = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        runNext()
    }

    func cancel() {
        if state == .waiting { state = .cancelled; return }
        guard state == .running else { return }
        if paused { paused = false }  // 멈춘 프로세스는 신호를 못 받으니 먼저 깨운다
        state = .cancelled
        ChildProcesses.log.notice("변환 취소: ffmpeg \(self.process?.processIdentifier ?? -1) 돌고 있음 \(self.process?.isRunning ?? false)")
        process?.terminate()
        // ffmpeg 는 첫 SIGTERM 에 인코더에 남은 프레임을 마저 내보내고 끝난다 → x265 는 수십 초 더 돈다.
        // 취소한 파일은 지우니 기다릴 까닭이 없다: 1초 안에 안 끝나면 강제로
        if let p = process {
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
        }
        stop()
    }

    /// 멈춰 있던 시간은 뺀다
    private var working: Double {
        Date().timeIntervalSince(started) - pausedTotal - (pausedAt.map { Date().timeIntervalSince($0) } ?? 0)
    }

    private func tick() {
        guard state == .running, !paused else { return }
        elapsed = working
        if progress > 0.02 {
            remaining = max(0, elapsed / progress - elapsed)
            estimatedBytes = Int64(Double(bytes) / progress)
        }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        elapsed = working
        for o in outputs { for t in o.temp { try? FileManager.default.removeItem(at: t) } }
    }

    private func runNext() {
        guard state == .running else { return }
        guard fileIndex < outputs.count else {
            progress = 1
            remaining = 0
            state = .finished
            stop()
            return
        }
        guard let ffmpeg else { fail("이 인코더를 쓸 ffmpeg 가 없습니다 (x264·x265 는 macOS 27 이상)"); return }
        let out = outputs[fileIndex]
        try? FileManager.default.createDirectory(at: out.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = ffmpeg
        p.arguments = out.args
        let pipe = Pipe(), errPipe = Pipe()
        p.standardOutput = pipe
        p.standardError = errPipe
        var buffer = ""
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                buffer += text
                while let nl = buffer.firstIndex(of: "\n") {
                    let line = String(buffer[..<nl])
                    buffer.removeSubrange(...nl)
                    self?.progressLine(line, output: out)
                }
            }
        }
        p.terminationHandler = { [weak self] proc in
            ChildProcesses.remove(proc)
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { self?.finished(proc.terminationStatus, error: err, output: out) }
        }
        do {
            try p.run()
            // 앱이 끝날 때 남기지 않게 적어 둔다 (끝까지 못 만들면 결과 파일도 지움)
            ChildProcesses.add(p, output: out.part)
            process = p
            applyPriority()
            if paused { kill(p.processIdentifier, SIGSTOP) }
        } catch {
            fail("ffmpeg 를 실행하지 못함: \(error.localizedDescription)")
        }
    }

    private func applyPriority() {
        guard let pid = process?.processIdentifier, process?.isRunning == true else { return }
        setpriority(PRIO_DARWIN_PROCESS, id_t(pid), lowPriority ? PRIO_DARWIN_BG : 0)
    }

    private func progressLine(_ line: String, output: EncodePlan.Output) {
        guard state == .running else { return }
        let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        switch parts[0] {
        case "out_time_us":
            if let us = Double(parts[1]), totalDuration > 0 {
                let t = min(output.duration, max(0, us / 1_000_000))
                progress = min(1, (doneDuration + t) / totalDuration)
            }
        case "total_size":
            if let b = Int64(parts[1]) { bytes = doneBytes + b }
        case "speed":
            speed = parts[1].trimmingCharacters(in: .whitespaces)
        default: break
        }
    }

    private func finished(_ status: Int32, error: String, output: EncodePlan.Output) {
        guard state == .running else {
            // 취소: 만들던 파일 지움
            try? FileManager.default.removeItem(at: output.part)
            return
        }
        guard status == 0 else {
            try? FileManager.default.removeItem(at: output.part)
            let last = error.split(separator: "\n").suffix(3).joined(separator: "\n")
            fail("\(output.url.lastPathComponent): \(last.isEmpty ? "ffmpeg 오류 \(status)" : last)")
            return
        }
        // 다 만들었으니 .part 를 뗀다. 그 사이 같은 이름 파일이 생겼으면 " (2)" 처럼 비켜 간다
        let fm = FileManager.default
        var final = output.url
        if fm.fileExists(atPath: final.path) {
            var taken = Set<String>()
            final = EncodePlan.outputURL(folder: output.url.deletingLastPathComponent(),
                                         name: output.url.deletingPathExtension().lastPathComponent,
                                         ext: output.url.pathExtension, taken: &taken)
        }
        do {
            try fm.moveItem(at: output.part, to: final)
        } catch {
            fail("\(output.url.lastPathComponent): 만든 파일의 이름을 바꾸지 못함 (\(error.localizedDescription))")
            return
        }
        let size = (try? fm.attributesOfItem(atPath: final.path)[.size] as? Int64) ?? 0
        doneBytes += size ?? 0
        bytes = doneBytes
        doneDuration += output.duration
        fileIndex += 1
        runNext()
    }

    private func fail(_ message: String) {
        state = .failed(message)
        stop()
    }
}

/// 변환 전 예상 크기
enum SizeEstimate {
    /// 비트레이트 지정·원본 그대로는 계산, 품질 기준은 짧은 조각을 시험 인코딩해 어림 (몇 초)
    static func estimate(clips: [Clip], settings e: EncodeSettings, metas: [URL: SourceMeta], completion: @escaping (Int64?) -> Void) {
        // 한 파일로 다시 압축하면 겹치는 전환 효과만큼 짧다
        let total = e.grouping == .joined && e.videoCodec != .copy ? EncodePlan.joinedLength(clips) : clips.reduce(0) { $0 + $1.length }
        guard total > 0 else { completion(nil); return }
        let audioBps: Double = switch e.audioCodec {
        case .none: 0
        case .aac: Double(e.audioBitrate) * 1000
        case .copy: 192_000  // 원본 소리 비트레이트를 따로 모르면 대략
        }
        // 소리는 트랙 수만큼 (구간마다 고른 트랙 수 × 길이)
        let audioBytes = audioBps / 8 * clips.reduce(0.0) { sum, c in
            sum + Double(EncodePlan.audioTracks(c, meta: metas[c.url] ?? SourceMeta(), settings: e).count) * c.length
        }
        switch (e.videoCodec, e.rateMode) {
        case (.copy, _):
            let bytes = clips.reduce(0.0) { sum, c in
                let rate = metas[c.url]?.bitRate ?? 0
                return sum + (rate > 0 ? rate : 4_000_000) / 8 * c.length
            }
            completion(Int64(bytes))
        case (_, .bitrate):
            completion(Int64(e.bitrate * 1_000_000 / 8 * total + audioBytes))
        case (_, .quality):
            sampleVideoRate(clips: clips, settings: e, metas: metas) { videoBps in
                guard let videoBps else { completion(nil); return }
                completion(Int64(videoBps / 8 * total + audioBytes))
            }
        }
    }

    /// 구간들에서 고르게 3초짜리 조각 최대 4개를 영상만 인코딩해 초당 비트 수를 잰다
    private static func sampleVideoRate(clips: [Clip], settings e: EncodeSettings, metas: [URL: SourceMeta], completion: @escaping (Double?) -> Void) {
        guard let ffmpeg = EncodePlan.ffmpeg(for: e) else { completion(nil); return }
        let total = clips.reduce(0) { $0 + $1.length }
        let count = min(4, max(1, Int(total / 10)))
        // 이어 붙인 시간에서 고르게 뽑은 자리 → (구간, 그 안의 시각)
        var picks: [(Clip, Double)] = []
        for k in 0..<count {
            var t = total * (Double(k) + 0.5) / Double(count)
            for c in clips {
                if t <= c.length { picks.append((c, c.start + max(0, min(t, c.length - 3)))); break }
                t -= c.length
            }
        }
        let all = clips.compactMap { metas[$0.url] }
        DispatchQueue.global(qos: .utility).async {
            var bits = 0.0, seconds = 0.0
            for (clip, t) in picks {
                let len = min(3, clip.length)
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("iEnc-sample-\(UUID().uuidString).mp4")
                var a = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-ss", String(format: "%.3f", t), "-t", String(format: "%.3f", len), "-i", clip.url.path, "-map", "0:v:0", "-an"]
                var vs = e
                if e.grouping == .joined, vs.resolution == .source { vs.resolution = .largest }
                if let vf = EncodePlan.videoFilter(vs, meta: metas[clip.url] ?? SourceMeta(), all: all) { a += ["-vf", vf] }
                a += EncodePlan.videoCodecArgs(e) + [tmp.path]
                let p = Process()
                p.executableURL = ffmpeg
                p.arguments = a
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else { continue }
                ChildProcesses.add(p, output: tmp)
                p.waitUntilExit()
                ChildProcesses.remove(p)
                if p.terminationStatus == 0, let size = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size]) as? Int64 {
                    bits += Double(size) * 8
                    seconds += len
                }
                try? FileManager.default.removeItem(at: tmp)
            }
            DispatchQueue.main.async { completion(seconds > 0 ? bits / seconds : nil) }
        }
    }
}

extension FF {
    static func bytes(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }

    static func duration(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}
