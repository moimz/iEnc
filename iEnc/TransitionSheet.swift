import AVKit
import SwiftUI

/// 타임라인 구간 경계의 ⚙ 단추: 마우스를 올리면 보이고, 효과를 넣은 경계는 늘 보인다 (◆).
/// "모든 구간을 한 파일로"일 때만 (구간마다 파일 하나면 경계가 없다)
struct BoundaryButton: View {
    @Bindable var model: AppModel
    let clip: Clip
    @State private var hover = false

    var body: some View {
        let set = !clip.transition.isNone
        ZStack {
            Color.clear.frame(width: 14)
            if hover || set {
                Button { model.editingTransition = clip.id } label: {
                    Image(systemName: set ? "diamond.fill" : "gearshape.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(set ? Color.black : Color.white)
                        .frame(width: 18, height: 18)
                        .background(set ? Color.yellow : Color(white: 0.35), in: Circle())
                }
                .buttonStyle(.plain)
                .help(set ? "전환 효과: \(summary(clip.transition))" : "전환 효과")
            }
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }

    private func summary(_ t: Transition) -> String {
        var parts: [String] = []
        if t.video != .none { parts.append("영상 \(t.video.label)") }
        if t.video.overlaps { parts.append("오디오 교차 페이드") } else if t.audio != .none { parts.append("오디오 \(t.audio.label)") }
        return parts.joined(separator: " · ")
    }
}

/// 전환 효과 시트: 위 = 미리보기, 아래 = 영상·오디오 효과와 길이, 맨 아래 = 미리보기 · 모든 경계에 적용 · 완료
struct TransitionSheet: View {
    @Bindable var model: AppModel
    let clipID: Clip.ID
    @Environment(\.dismiss) private var dismiss
    @State private var player = AVPlayer()
    @State private var job: EncodeJob?
    /// 미리보기를 만든 설정 (바뀌면 "다시 미리보기")
    @State private var previewedWith: Transition?
    @State private var previewFile: URL?

    private static let durations: [Double] = [0.5, 1, 1.5, 2, 3]

    private var index: Int? { model.clips.firstIndex { $0.id == clipID } }
    private var t: Binding<Transition> {
        Binding(get: { index.map { model.clips[$0].transition } ?? Transition() },
                set: { v in if let i = index { model.clips[i].transition = v } })
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            preview
            Form {
                Section {
                    Picker("영상 효과", selection: t.video) {
                        ForEach(Transition.Video.allCases) { v in
                            Text(v.label).tag(v)
                            if v == .black { Divider() }
                        }
                    }
                    if t.wrappedValue.video != .none {
                        durationPicker("영상 효과 길이", t.videoDuration)
                    }
                    if t.wrappedValue.video.overlaps {
                        LabeledContent("오디오 효과") { Text("교차 페이드 (영상 효과와 함께)").foregroundStyle(.secondary) }
                    } else {
                        Picker("오디오 효과", selection: t.audio) {
                            ForEach(Transition.Audio.allCases) { Text($0.label).tag($0) }
                        }
                        if t.wrappedValue.audio != .none {
                            if t.wrappedValue.video == .black {
                                Toggle("영상 효과와 같은 길이", isOn: t.linked)
                            }
                            if !(t.wrappedValue.video == .black && t.wrappedValue.linked) {
                                durationPicker("오디오 효과 길이", t.audioDuration)
                            }
                        }
                    }
                } footer: {
                    Text(footer)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(height: 230)
            buttons
        }
        .frame(width: 560)
        .onChange(of: t.wrappedValue) { _, new in
            // 길이 맞추기: 검게 전환 + 소리 디졸브면 오디오 길이를 영상 길이로
            if new.linked && new.video == .black && new.audioDuration != new.videoDuration { t.wrappedValue.audioDuration = new.videoDuration }
        }
        .onDisappear {
            job?.cancel()
            player.pause()
            if let previewFile { try? FileManager.default.removeItem(at: previewFile) }
        }
    }

    private var header: some View {
        HStack {
            Text("전환 효과").font(.headline)
            if let i = index {
                Text("구간 #\(i + 1) → #\(i + 2)").foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var preview: some View {
        ZStack {
            Color.black
            if previewFile != nil, job?.state != .running {
                PlayerView(player: player)
            } else if let job, job.state == .running {
                VStack(spacing: 8) {
                    ProgressView(value: job.progress).frame(width: 200)
                    Text("미리보기를 만드는 중…").font(.caption).foregroundStyle(.white.opacity(0.7))
                }
            } else if case .failed(let message)? = job?.state {
                Text("미리보기를 만들지 못했습니다\n\(message)").font(.caption).foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center).padding()
            } else {
                Text("전환 효과 미리보기를 누르면 경계 앞뒤 10초를 지금 설정으로 변환해 보여 줍니다")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center).padding()
            }
        }
        .frame(height: 300)
    }

    private var buttons: some View {
        HStack {
            Button(previewedWith != nil && previewedWith != t.wrappedValue ? "다시 미리보기" : "전환 효과 미리보기") { makePreview() }
                .disabled(index.map { $0 >= model.clips.count - 1 } ?? true || job?.state == .running)
            Spacer()
            Button("모든 경계에 적용") {
                let v = t.wrappedValue
                for i in model.clips.indices { model.clips[i].transition = v }
            }
            .help("모든 구간 경계에 같은 효과 적용")
            Button("완료") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(16)
    }

    private var footer: String {
        var lines: [String] = []
        if model.encode.videoCodec == .copy { lines.append("효과는 다시 압축할 때만 적용됩니다 (지금 변환 방식: 원본 그대로).") }
        if t.wrappedValue.video.overlaps { lines.append("앞뒤 구간이 효과 길이만큼 겹쳐, 전체 길이가 그만큼 짧아집니다.") }
        return lines.joined(separator: "\n")
    }

    private func durationPicker(_ title: String, _ value: Binding<Double>) -> some View {
        Picker(title, selection: value) {
            ForEach(Self.durations, id: \.self) { d in Text(d == 0.5 ? "0.5초" : "\(String(format: "%g", d))초").tag(d) }
        }
    }

    /// 경계 앞 구간 끝 10초 + 뒤 구간 처음 10초를 작게 변환해 재생
    private func makePreview() {
        guard let i = index, i + 1 < model.clips.count, let ffmpeg = Bundle.main.url(forAuxiliaryExecutable: "ffmpeg") else { return }
        player.pause()
        if let previewFile { try? FileManager.default.removeItem(at: previewFile) }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("iEnc-transition-\(UUID().uuidString).mp4")
        let plan = EncodePlan.transitionPreview(model.clips[i], model.clips[i + 1], metas: model.metas, settings: model.encode, output: out)
        let job = EncodeJob(outputs: [plan], ffmpeg: ffmpeg)
        self.job = job
        previewFile = nil
        previewedWith = t.wrappedValue
        job.start()
        Task { @MainActor in
            while job.state == .running { try? await Task.sleep(for: .milliseconds(200)) }
            guard job.state == .finished else { return }
            previewFile = out
            player.replaceCurrentItem(with: AVPlayerItem(url: out))
            player.play()
        }
    }
}

/// AppKit AVPlayerView (SwiftUI 의 VideoPlayer 는 이 앱에서 띄우는 순간 AVKit 안에서 강제 종료됐다, 2026-12-12)
private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
}
