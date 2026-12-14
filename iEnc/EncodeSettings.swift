import Foundation

/// 인코딩 설정 값 (화면만 먼저: 변환 기능은 아직 없다).
/// 인코딩은 ffmpeg 실행 파일 + VideoToolbox 하드웨어 인코더로 할 계획 (Ai/iEnc.md "정한 것").
struct EncodeSettings: Equatable {
    // MARK: 영상
    /// 하드웨어 = VideoToolbox(미디어 엔진, CPU 거의 안 씀, 빠르지만 같은 화질이면 큼)
    /// CPU = x265·x264 (GPL ffmpeg-gpl, macOS 27+, 성능 코어를 다 써서 같은 화질이면 작음)
    enum VideoCodec: String, CaseIterable, Identifiable {
        case hevc = "HEVC · 하드웨어"
        case h264 = "H.264 · 하드웨어"
        case x265 = "HEVC · x265 (CPU)"
        case x264 = "H.264 · x264 (CPU)"
        case copy = "원본 그대로 (다시 압축 안 함)"
        var id: Self { self }
        var isSoftware: Bool { self == .x265 || self == .x264 }
        var isHEVC: Bool { self == .hevc || self == .x265 }
    }
    /// 소프트웨어 인코더가 장면마다 들이는 수고 (CPU 사용량이 아니라 같은 화질을 얼마나 작게 담느냐)
    enum Preset: String, CaseIterable, Identifiable {
        case fast = "속도 우선"
        case medium = "균형"
        case small = "압축률 우선"
        var id: Self { self }
        var x26x: String {
            switch self {
            case .fast: "veryfast"
            case .medium: "medium"
            case .small: "slow"
            }
        }
    }
    /// 하드웨어 HEVC 인코더(VideoToolbox)가 속도와 화질 중 무엇을 앞세울지 (H.264 는 차이 없음)
    enum HWPriority: String, CaseIterable, Identifiable {
        case speed = "속도 우선"
        case quality = "화질 우선"
        var id: Self { self }
    }
    enum RateMode: String, CaseIterable, Identifiable {
        case quality = "품질 기준"
        case bitrate = "비트레이트"
        var id: Self { self }
    }
    /// 원본 = 구간마다 제 해상도 (한 파일로 합칠 땐 가장 큰 것). 해상도가 다른 여러 파일을 합칠 수 있어서 가장 큰/작은 원본도 고른다
    enum Resolution: Int, CaseIterable, Identifiable {
        case source = 0, largest = -1, smallest = -2, p2160 = 2160, p1440 = 1440, p1080 = 1080, p720 = 720, p480 = 480
        var id: Self { self }
        var label: String {
            switch self {
            case .source: "원본"
            case .largest: "원본 중 가장 큰 것"
            case .smallest: "원본 중 가장 작은 것"
            default: "\(rawValue)p"
            }
        }
    }
    /// 출력 화면과 원본의 가로세로 비율이 다를 때 (예: 4:3 과 16:9 구간을 한 파일로)
    enum Fit: String, CaseIterable, Identifiable {
        case letterbox = "비율 유지 (검은 여백)"
        case crop = "꽉 채우기 (가장자리 자름)"
        var id: Self { self }
    }
    enum FrameRate: Double, CaseIterable, Identifiable {
        case source = 0, fps60 = 60, fps30 = 30, fps25 = 25, fps24 = 24
        var id: Self { self }
        var label: String { self == .source ? "원본" : "\(Int(rawValue))" }
    }
    enum Deinterlace: String, CaseIterable, Identifiable {
        case auto = "자동", off = "끔", on = "켬"
        var id: Self { self }
    }

    var videoCodec = VideoCodec.hevc
    var rateMode = RateMode.quality
    /// VideoToolbox 품질 (1~100, 높을수록 좋고 큼)
    var quality = 60.0
    /// 소프트웨어 인코더 화질 (CRF, 낮을수록 좋고 큼. x264 기본 23, x265 기본 28)
    var crf = 22.0
    var preset = Preset.medium
    var hwPriority = HWPriority.speed
    /// 비트레이트 (Mbps)
    var bitrate = 6.0
    var resolution = Resolution.source
    var fit = Fit.letterbox
    var frameRate = FrameRate.source
    var tenBit = false
    var deinterlace = Deinterlace.auto

    // MARK: 소리
    enum AudioCodec: String, CaseIterable, Identifiable {
        case aac = "AAC"
        case copy = "원본 그대로"
        case none = "소리 없음"
        var id: Self { self }
    }
    enum Channels: String, CaseIterable, Identifiable {
        case source = "원본", stereo = "스테레오", mono = "모노"
        var id: Self { self }
    }

    var audioCodec = AudioCodec.aac
    var audioBitrate = 192
    var channels = Channels.stereo
    var normalizeLoudness = false
    /// 한 파일로 합칠 때 구간 경계마다 소리를 아주 짧게(25ms) 줄였다 키워 "틱" 잡음을 없앤다
    var smoothCuts = true

    // MARK: 출력
    enum Container: String, CaseIterable, Identifiable {
        case mp4 = "MP4", mkv = "MKV", mov = "MOV"
        var id: Self { self }
    }
    enum Grouping: String, CaseIterable, Identifiable {
        case perClip = "구간마다 파일 하나"
        case joined = "모든 구간을 한 파일로"
        var id: Self { self }
    }

    var container = Container.mp4
    var grouping = Grouping.perClip
    var keepMetadata = true
}

/// 앱 설정(⌘,)에 두는 저장 방식: 위치 · 파일 이름 규칙
/// 저장 값은 고정 영문 키, 화면 글자는 label (글자를 바꿔도 저장된 설정이 풀리지 않게)
enum SaveLocation: String, CaseIterable, Identifiable {
    case source, folder, ask
    var id: Self { self }
    var label: String {
        switch self {
        case .source: "원본과 같은 폴더"
        case .folder: "특정 폴더"
        case .ask: "매번 묻기"
        }
    }

    /// 예전 빌드는 화면 글자를 그대로 저장했다 ("정한 폴더" 등) → 영문 키로 옮긴다 (앱 시작 때 한 번)
    static func migrate() {
        let d = UserDefaults.standard
        let old = ["원본과 같은 폴더": "source", "정한 폴더": "folder", "특정 폴더": "folder", "매번 묻기": "ask"]
        if let v = d.string(forKey: "saveLocation"), let key = old[v] { d.set(key, forKey: "saveLocation") }
    }
}

enum FileNameTemplate {
    static let key = "fileNameTemplate"
    static let defaultValue = "{이름}_iEnc_{번호}"
    /// 넣을 수 있는 칸: (칸, 설명)
    static let tokens: [(String, String)] = [
        ("{이름}", "원본 파일 이름"),
        ("{번호}", "구간 번호 01, 02…"),
        ("{시작}", "구간 시작 시각"),
        ("{날짜}", "변환한 날짜"),
    ]

    /// 규칙을 실제 이름으로 (확장자 제외)
    static func render(_ template: String, name: String, number: Int, start: Double, date: Date = .now) -> String {
        let clock = FF.clock(start).replacingOccurrences(of: ":", with: "-")
        let day = date.formatted(.iso8601.year().month().day())
        return template
            .replacingOccurrences(of: "{이름}", with: name)
            .replacingOccurrences(of: "{번호}", with: String(format: "%02d", number))
            .replacingOccurrences(of: "{시작}", with: clock)
            .replacingOccurrences(of: "{날짜}", with: day)
    }
}
