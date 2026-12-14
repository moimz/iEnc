import SwiftUI

/// 화면 아래 타임라인: 자른 구간을 순서대로 붙여 놓은 영상 한 줄 + 소리 한 줄.
/// 구간 폭 = 길이 × 확대 비율. 누르면 위 재생바에 그 구간이 열리고(노란 테두리), 끌어서 순서를 바꾼다.
/// 소리 줄의 가로 선을 위아래로 끌면 구간 음량(dB)이 바뀐다.
struct ClipTimeline: View {
    @Bindable var model: AppModel
    /// 확대 정도 0(전체 보기)~1(최대 확대), 로그 눈금
    @State private var zoom: Double = 0
    @State private var pinchBase: Double?

    static let videoHeight: CGFloat = 52
    static let audioHeight: CGFloat = 38
    static let rulerHeight: CGFloat = 20
    private let spacing: CGFloat = 3
    /// 최대 확대: 1초에 80pt
    private let maxPPS: Double = 80

    var body: some View {
        VStack(spacing: 0) {
            header
            GeometryReader { geo in
                let total = model.clips.reduce(0) { $0 + $1.length }
                // 전체 보기 = 구간들이 타임라인 폭을 꽉 채움
                let usable = max(100, geo.size.width - 24 - spacing * CGFloat(max(0, model.clips.count - 1)))
                let fitPPS = total > 0 ? Double(usable) / total : 1
                let maxZoom = max(1, maxPPS / fitPPS)
                let pps = fitPPS * exp(zoom * log(maxZoom))
                let widths = model.clips.map { max(28, CGFloat($0.length * pps)) }
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 3) {
                        TimeRuler(lengths: model.clips.map(\.length), widths: widths, spacing: spacing, pps: pps)
                            .frame(width: widths.reduce(0, +) + spacing * CGFloat(max(0, widths.count - 1)), height: Self.rulerHeight)
                        HStack(alignment: .top, spacing: spacing) {
                            ForEach(Array(model.clips.enumerated()), id: \.element.id) { i, clip in
                                ClipBlock(model: model, clip: clip, width: widths[i])
                                    .overlay(alignment: .trailing) {
                                        // 구간 경계 ⚙: 한 파일로 합칠 때만 (구간마다 파일 하나면 경계가 없다)
                                        if model.encode.grouping == .joined && i < model.clips.count - 1 {
                                            BoundaryButton(model: model, clip: clip)
                                                .offset(x: 7 + spacing / 2)
                                        }
                                    }
                                    .zIndex(Double(model.clips.count - i))
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .scrollIndicators(.visible)
                .gesture(
                    MagnifyGesture()
                        .onChanged { v in
                            if pinchBase == nil { pinchBase = zoom }
                            let step = log(v.magnification) / log(max(1.001, maxZoom))
                            zoom = min(1, max(0, (pinchBase ?? zoom) + step))
                        }
                        .onEnded { _ in pinchBase = nil }
                )
            }
            .frame(height: Self.rulerHeight + 3 + Self.videoHeight + Self.audioHeight + 2 + 12 + 12)
            .sheet(isPresented: Binding(get: { model.editingTransition != nil }, set: { if !$0 { model.editingTransition = nil } })) {
                if let id = model.editingTransition { TransitionSheet(model: model, clipID: id) }
            }
            // 빈 타임라인 안내는 타임라인 칸 전체의 가운데 (스크롤 칸 위에 두면 내용 높이 기준이라 위로 붙는다)
            .overlay {
                if model.clips.isEmpty {
                    Text("먼저 구간을 추가(⌘K)하여 주세요.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                }
            }
        }
        .background(Color(white: 0.11))
    }

    private var header: some View {
        // 한 파일로 합칠 땐 겹치는 전환 효과만큼 짧다
        let total = model.encode.grouping == .joined && model.encode.videoCodec != .copy
            ? EncodePlan.joinedLength(model.clips) : model.clips.reduce(0) { $0 + $1.length }
        return HStack(spacing: 8) {
            Text("타임라인").font(.subheadline.weight(.semibold))
            if !model.clips.isEmpty {
                Text("구간 \(model.clips.count)개 · \(FF.clock(total))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button { zoom = max(0, zoom - 0.1) } label: { Image(systemName: "minus.magnifyingglass") }
                .keyboardShortcut("-", modifiers: .command)
                .help("축소 (⌘−)")
            Slider(value: $zoom, in: 0...1)
                .frame(width: 120)
                .controlSize(.mini)
            Button { zoom = min(1, zoom + 0.1) } label: { Image(systemName: "plus.magnifyingglass") }
                .keyboardShortcut("=", modifiers: .command)
                .help("확대 (⌘+)")
            Button("전체 보기") { zoom = 0 }
                .keyboardShortcut("0", modifiers: .command)
                .help("모든 구간을 한 화면에 (⌘0)")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .disabled(model.clips.isEmpty)
    }

}

/// 영상 길이를 넘는 부분: 붉은 빗금
private struct Hatch: View {
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.red.opacity(0.25)))
            var p = Path()
            var x: CGFloat = -size.height
            while x < size.width {
                p.move(to: CGPoint(x: x, y: size.height))
                p.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 8
            }
            ctx.stroke(p, with: .color(.red.opacity(0.7)), lineWidth: 1.5)
        }
    }
}

/// 타임라인 위 시간 눈금자: 구간을 이어 붙인 결과(변환한 영상)의 시각. 확대 정도에 맞춰 눈금 간격을 고른다.
/// 구간 폭은 짧으면 최소 폭이 있어 시간과 딱 비례하지 않으므로, 구간마다 그 안에서 시각 → x 를 바꾼다
private struct TimeRuler: View {
    let lengths: [Double]
    let widths: [CGFloat]
    let spacing: CGFloat
    let pps: Double

    /// 글자 눈금 간격 후보 (초)
    private static let steps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200]

    var body: some View {
        Canvas { ctx, size in
            guard !lengths.isEmpty else { return }
            let major = Self.steps.first { $0 * pps >= 72 } ?? 7200
            let minor = major / (major >= 60 && Int(major) % 300 == 0 ? 5 : (Int(major) % 5 == 0 ? 5 : 2))
            let total = lengths.reduce(0, +)
            // 시각 → x
            var starts: [(t: Double, x: CGFloat)] = []
            var t = 0.0, x: CGFloat = 0
            for i in lengths.indices {
                starts.append((t, x))
                t += lengths[i]; x += widths[i] + spacing
            }
            func xAt(_ time: Double) -> CGFloat {
                var i = starts.count - 1
                while i > 0 && starts[i].t > time { i -= 1 }
                let len = max(0.000_001, lengths[i])
                return starts[i].x + CGFloat(min(1, (time - starts[i].t) / len)) * widths[i]
            }
            let color = Color.white.opacity(0.35)
            var ticks = Path()
            var k = 0.0
            while k <= total + 0.000_1 {
                let px = xAt(k)
                let isMajor = abs((k / major).rounded() * major - k) < 0.001
                ticks.move(to: CGPoint(x: px + 0.5, y: size.height))
                ticks.addLine(to: CGPoint(x: px + 0.5, y: size.height - (isMajor ? 7 : 3)))
                if isMajor && px + 46 <= size.width {  // 오른쪽 끝에서 잘릴 글자는 안 씀
                    // 글자는 눈금자 맨 위부터 (틀 밖으로 나가 잘리지 않게)
                    ctx.draw(Text(Self.label(k)).font(.system(size: 9, weight: .medium).monospacedDigit()).foregroundStyle(.secondary),
                             at: CGPoint(x: px + 3, y: 1), anchor: .topLeading)
                }
                k += minor
            }
            ctx.stroke(ticks, with: .color(color), lineWidth: 1)
            // 구간 경계 표시
            var edges = Path()
            for s in starts.dropFirst() {
                edges.move(to: CGPoint(x: s.x - spacing / 2, y: 0))
                edges.addLine(to: CGPoint(x: s.x - spacing / 2, y: size.height))
            }
            ctx.stroke(edges, with: .color(.yellow.opacity(0.35)), lineWidth: 1)
        }
    }

    private static func label(_ t: Double) -> String {
        let s = Int(t.rounded())
        return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

/// 타임라인 구간 하나: 위 영상 줄(그림) + 아래 소리 줄(파형 + 음량 선)
private struct ClipBlock: View {
    @Bindable var model: AppModel
    let clip: Clip
    let width: CGFloat
    @State private var dragGain: Double?
    @State private var dropTarget = false

    private var selected: Bool { model.selectedClipID == clip.id }

    var body: some View {
        VStack(spacing: 2) {
            videoLane
            audioLane
        }
        .frame(width: width)
        .overlay {
            // 영상 없음 (프로젝트를 열었는데 파일이 없음) · 영상보다 긴 부분 (빗금, 구간 값은 그대로)
            if model.isMissing(clip.url) {
                ZStack {
                    Color.black.opacity(0.6)
                    Label("영상 없음", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .allowsHitTesting(false)
            } else if case let over = model.overflow(of: clip), over > 0.05, clip.length > 0 {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Hatch()
                        .frame(width: min(width, width * CGFloat(over / clip.length)))
                        .overlay(alignment: .topTrailing) {
                            Text("영상보다 \(FF.clock(over)) 김")
                                .font(.system(size: 9, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 3)
                                .background(.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 3))
                                .foregroundStyle(.white)
                                .padding(3)
                        }
                }
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .allowsHitTesting(false)
            }
        }
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.yellow, lineWidth: 3)
                    .padding(-2)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            // 끌어 놓을 구간 표시 (왼쪽 반에 놓으면 앞, 오른쪽 반이면 뒤)
            if dropTarget {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            model.selectedClipID = clip.id
            // 누른 구간의 소리 파형을 읽는다 (안 읽은 부분만, 이미 고른 구간을 다시 눌러도)
            model.requestWave(for: clip)
        }
        // 놓은 자리가 구간 왼쪽 반이면 이 구간 앞, 오른쪽 반이면 뒤로
        .dropDestination(for: String.self) { items, location in
            guard let id = items.first.flatMap(UUID.init(uuidString:)) else { return false }
            model.moveClip(id, beside: clip.id, after: location.x > width / 2)
            return true
        } isTargeted: { dropTarget = $0 }
        .contextMenu {
            Button("음량 0 dB") { model.setGain(clip.id, 0) }
            Button("음량 +6 dB") { model.setGain(clip.id, clip.gain + 6) }
            Button("음량 −6 dB") { model.setGain(clip.id, clip.gain - 6) }
            let tracks = model.metas[clip.url]?.audioTracks ?? []
            if !tracks.isEmpty {
                Divider()
                Menu("오디오 트랙") {
                    if tracks.count > 1 {
                        Toggle("모두", isOn: Binding(get: { clip.audioTracks == nil }, set: { _ in model.setClipTracks(clip.id, toggle: nil) }))
                    }
                    Toggle("없음", isOn: Binding(get: { clip.audioTracks == [] }, set: { _ in model.setClipTracks(clip.id, toggle: -1) }))
                    Divider()
                    ForEach(tracks.indices, id: \.self) { i in
                        Toggle(tracks[i].label(i + 1), isOn: Binding(get: { (clip.audioTracks ?? Array(tracks.indices)).contains(i) },
                                                                    set: { _ in model.setClipTracks(clip.id, toggle: i) }))
                    }
                }
            }
            Divider()
            Button("Finder에서 보기") { model.reveal(clip.url) }
            Divider()
            Button("삭제") { model.delete([clip.id]) }
        }
        .help("\(clip.url.lastPathComponent)\n\(FF.clock(clip.start)) – \(FF.clock(clip.end)) (\(FF.clock(clip.length)))")
    }

    // MARK: 영상 줄

    private var videoLane: some View {
        let h = ClipTimeline.videoHeight
        let thumbW = h * 16 / 9
        let count = max(1, min(400, Int((width / thumbW).rounded(.up))))
        let images = model.laneImages[clip.id] ?? []
        return HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { i in
                ZStack {
                    Color(white: 0.2)
                    if i < images.count, let image = images[i] {
                        Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fill)
                    }
                }
                .frame(width: width / CGFloat(count), height: h)
                .clipped()
            }
        }
        .frame(width: width, height: h)
        .overlay(alignment: .topLeading) {
            Text(clip.url.deletingPathExtension().lastPathComponent)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 3))
                .foregroundStyle(.white)
                .padding(3)
                .frame(maxWidth: width, alignment: .leading)
        }
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 5, topTrailingRadius: 5))
        .draggable(clip.id.uuidString) {
            Text(clip.url.lastPathComponent).padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
        .onAppear { model.requestLane(clip.id, count: count, height: Int(h * 2)) }
        .onChange(of: count) { model.requestLane(clip.id, count: count, height: Int(h * 2)) }
        .onChange(of: clip.start) { model.requestLane(clip.id, count: count, height: Int(h * 2)); waveIfSelected() }
        .onChange(of: clip.end) { model.requestLane(clip.id, count: count, height: Int(h * 2)); waveIfSelected() }
        // 영상 교체로 구간이 가리키는 파일이 바뀌면 그림도 새로
        .onChange(of: clip.url) { model.requestLane(clip.id, count: count, height: Int(h * 2)) }
    }

    /// 고른 구간의 범위가 바뀌면 늘어난 부분의 파형도 읽는다
    private func waveIfSelected() {
        if model.selectedClipID == clip.id { model.requestWave(for: clip) }
    }

    // MARK: 소리 줄

    /// dB → 위에서부터의 y 비율 (위 = +12, 아래 = −30)
    private func y(_ db: Double) -> Double {
        let r = Clip.gainRange
        return 1 - (db - r.lowerBound) / (r.upperBound - r.lowerBound)
    }

    private var audioLane: some View {
        let h = ClipTimeline.audioHeight
        // 영상마다 읽어 둔 파형에서 이 구간 몫만 (같은 범위는 다른 구간 · 다른 프로젝트에서 다시 읽지 않는다)
        let wave = model.sourceWaves[clip.url]
        let span = wave?.range(clip.start, clip.end) ?? 0..<0
        let clipFilled = wave?.coveredFraction(clip.start, clip.end) ?? 0
        let reading = model.waveReading.map { $0.url == clip.url && $0.end > clip.start && $0.start < clip.end } ?? false
        let gain = dragGain ?? clip.gain
        return Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.10, green: 0.17, blue: 0.24)))
            if let wave, !span.isEmpty {
                // 한 픽셀 칸마다 그 사이 묶음들의 최댓값. 연한 색 = 순간 최댓값(peak), 진한 색 = 평균 세기(RMS)
                let n = span.count
                let base = span.lowerBound
                let cols = max(1, Int(size.width))
                let len = max(0.001, clip.end - clip.start)
                // 진폭의 제곱근 눈금: dB 눈금은 방송 소리가 늘 꽉 차 보이고, 그냥 진폭은 대사가 너무 작게 보인다
                let amp = pow(10, gain / 20)
                func bar(_ v: Float) -> CGFloat {
                    CGFloat(min(1, (Double(v) * amp).squareRoot())) * size.height
                }
                var peakPath = Path(), rmsPath = Path()
                for c in 0..<cols {
                    // 읽은 범위만 그린다 (안 읽은 곳은 빈칸)
                    guard wave.isCovered(clip.start + (Double(c) + 0.5) / Double(cols) * len) else { continue }
                    let a = base + c * n / cols
                    let b = base + min(n, max(c * n / cols + 1, (c + 1) * n / cols))
                    var p: Float = 0, r: Float = 0
                    for k in a..<b {
                        if wave.peak[k] > p { p = wave.peak[k] }
                        if wave.rms[k] > r { r = wave.rms[k] }
                    }
                    let ph = max(0.5, bar(p)), rh = max(0.5, bar(r))
                    peakPath.addRect(CGRect(x: CGFloat(c), y: size.height - ph, width: 1, height: ph))
                    rmsPath.addRect(CGRect(x: CGFloat(c), y: size.height - rh, width: 1, height: rh))
                }
                ctx.fill(peakPath, with: .color(Color(red: 0.35, green: 0.72, blue: 0.95).opacity(0.45)))
                ctx.fill(rmsPath, with: .color(Color(red: 0.42, green: 0.78, blue: 1.0)))
            }
            // 음량 선
            let ly = size.height * y(gain)
            ctx.stroke(Path { $0.move(to: CGPoint(x: 0, y: ly)); $0.addLine(to: CGPoint(x: size.width, y: ly)) },
                       with: .color(.white.opacity(0.9)), lineWidth: 1.5)
        }
        .frame(width: width, height: h)
        .overlay {
            // 이 구간을 읽기 시작했는데 아직 거의 못 채웠으면 돌아가는 표시 (NAS 의 긴 구간은 수십 초 걸린다)
            if reading && clipFilled < 0.03 { ProgressView().controlSize(.mini) }
        }
        .overlay {
            // 소리를 빼고 자른 구간은 흐리게 (변환하면 소리가 없다)
            if clip.audioTracks == [] { Color.black.opacity(0.55).allowsHitTesting(false) }
        }
        .overlay(alignment: .topLeading) {
            // 넣을 소리 트랙 (트랙이 여럿이거나 소리를 뺀 구간만)
            if let text = model.trackSummary(clip.audioTracks, of: clip.url) {
                Label(text, systemImage: clip.audioTracks == [] ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 3)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
                    .foregroundStyle(.white)
                    .padding(2)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if dragGain != nil || clip.gain != 0 {
                Text(String(format: "%+.1f dB", gain))
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 3)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
                    .foregroundStyle(.white)
                    .padding(2)
            }
        }
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 5, bottomTrailingRadius: 5))
        .pointerStyle(.rowResize)
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { v in
                    let span = Clip.gainRange.upperBound - Clip.gainRange.lowerBound
                    let d = clip.gain - Double(v.translation.height / h) * span
                    dragGain = min(Clip.gainRange.upperBound, max(Clip.gainRange.lowerBound, (d * 2).rounded() / 2))
                }
                .onEnded { _ in
                    if let dragGain { model.setGain(clip.id, dragGain) }
                    dragGain = nil
                }
        )
        .help("위아래로 끌어 음량 조절 (오른쪽 클릭: 0 dB · ±6 dB)")
    }
}
