import Foundation
import Observation

/// 열린 프로젝트 하나 (제목 막대 프로젝트 단추로 바꾼다). 프로젝트마다 따로인 것: 타임라인 구간 · 전환 효과 ·
/// 인코딩 설정 · 자막 설정 · 변환 작업 · 저장 파일. 영상 목록 · 파형 · 미리보기는 모든 프로젝트가 같이 쓴다 (AppModel)
@Observable
final class ProjectState: Identifiable {
    let id = UUID()

    var clips: [Clip] = []
    var encode = EncodeSettings()
    var subtitle = SubtitleDraft()
    var clipSubtitles: [Clip.ID: ClipSubtitle] = [:]
    /// 변환 중·대기 중·끝난 작업
    var job: EncodeJob?
    var estimate: Int64?
    var estimating = false
    @ObservationIgnored var estimateToken = 0
    /// 저장한 프로젝트 파일 (nil = 저장 전)
    var projectURL: URL?
    /// 마지막으로 저장(열기)한 내용 — 지금 내용과 다르면 저장 안 한 변경
    var savedData: Data?
    /// 영상 길이를 넘는 구간을 영상 범위만 변환하기로 함
    var clampOverflow = false
    /// 고른 타임라인 구간
    var selectedClipID: Clip.ID?
    /// 자를 구간에 넣을 오디오 트랙 (편집 중 값)
    var cutTracks: [Int]?
    /// 다른 프로젝트로 바꿀 때 보던 영상과 구간 (돌아오면 다시 연다)
    var lastView: (url: URL, inPoint: Double, outPoint: Double, position: Double)?

    /// 구간이 하나도 없고 저장한 적도 없는 빈 프로젝트
    var isEmpty: Bool { clips.isEmpty && projectURL == nil }

    init(encode: EncodeSettings = EncodeSettings()) {
        self.encode = encode
    }
}
