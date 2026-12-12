import CoreGraphics
import Foundation

/// 타임라인의 자른 구간 하나: 어느 파일의 어디부터 어디까지 + 음량
struct Clip: Identifiable, Equatable {
    let id = UUID()
    var url: URL
    var start: Double
    var end: Double
    /// 음량 조절 (dB, 0 = 그대로). 변환할 때 적용 (아직 변환 기능 없음)
    var gain: Double = 0
    /// 넣을 소리 트랙 (원본의 몇 번째 소리 트랙, 0부터). nil = 모두, 빈 배열 = 소리 없이
    var audioTracks: [Int]? = nil
    /// 이 구간 뒤 경계의 전환 효과 (한 파일로 합칠 때만, 마지막 구간은 쓰지 않음). 구간을 옮기면 같이 옮겨 간다
    var transition = Transition()

    var length: Double { max(0, end - start) }

    static let gainRange: ClosedRange<Double> = -30...12
}

/// 왼쪽 사이드바의 불러온 영상 하나. 파형은 영상 전체를 한 번만 만들고 구간은 그 일부를 잘라 쓴다
struct Source: Identifiable, Equatable {
    let id = UUID()
    var url: URL
    var duration: Double = 0
    var thumbnail: CGImage?
    /// 썸네일을 뽑아 봤는지 (소리만 있는 파일은 그림이 없다)
    var thumbnailTried = false
    /// 프로젝트를 열었는데 파일이 없음 (옮겼거나 NAS 연결이 끊김) → "영상 교체…"
    var missing = false

    static func == (a: Source, b: Source) -> Bool {
        a.id == b.id && a.url == b.url && a.duration == b.duration && a.thumbnail === b.thumbnail && a.thumbnailTried == b.thumbnailTried && a.missing == b.missing
    }
}

/// 구간 경계 전환 효과 (구간 뒤쪽 경계). rawValue 는 프로젝트 파일에 들어가는 고정 키, 화면 글자는 label
struct Transition: Equatable {
    /// 영상 효과가 앞뒤를 겹치게 하면(xfade) 소리는 그 길이만큼 늘 겹쳐 바꾼다(acrossfade) — 안 그러면 영상만 짧아져 소리가 밀린다.
    /// 그래서 여기 고르는 소리 효과는 영상이 겹치지 않을 때(없음·검게 전환)만 쓴다
    enum Audio: String, CaseIterable, Identifiable {
        case none, dip
        var id: Self { self }
        var label: String {
            switch self {
            case .none: "없음"
            case .dip: "소리 디졸브"
            }
        }
    }
    /// black 은 앞뒤가 겹치지 않는 페이드(검게 → 밝게), 그 밖은 ffmpeg xfade (앞뒤가 겹쳐 전체 길이가 준다)
    enum Video: String, CaseIterable, Identifiable {
        case none, black, fade, slideleft, slideright, wipeleft, wiperight, zoomin, circleopen, radial, pixelize, hblur
        var id: Self { self }
        var label: String {
            switch self {
            case .none: "없음"
            case .black: "검게 전환"
            case .fade: "디졸브"
            case .slideleft: "밀어내기 (왼쪽)"
            case .slideright: "밀어내기 (오른쪽)"
            case .wipeleft: "닦아내기 (왼쪽)"
            case .wiperight: "닦아내기 (오른쪽)"
            case .zoomin: "확대"
            case .circleopen: "원형"
            case .radial: "시계"
            case .pixelize: "모자이크"
            case .hblur: "흐림"
            }
        }
        /// 앞뒤 구간이 겹치는 효과 (xfade)
        var overlaps: Bool { self != .none && self != .black }
    }

    var audio = Audio.none
    var video = Video.none
    var audioDuration = 1.0
    var videoDuration = 1.0
    /// 소리·영상 길이를 함께 맞춤
    var linked = true

    var isNone: Bool { audio == .none && video == .none }
    /// 겹치는 길이 (이만큼 전체 길이가 준다): 영상이 겹치는 효과일 때만, 소리도 같은 길이로 겹쳐 바꾼다
    var overlap: Double { video.overlaps ? videoDuration : 0 }
}
