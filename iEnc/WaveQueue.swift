import Foundation
import os

/// 파형 읽기 차례: 누른 구간 중 아직 안 읽은 범위를 줄 세워 한 번에 하나씩 읽는다 (NAS 가 힘들지 않게).
/// 썸네일을 만들거나 어느 프로젝트든 변환하는 동안에는 쉬었다가, 끝나면 멈춘 자리부터 잇는다
struct WaveTask: Equatable {
    var url: URL
    var start: Double
    var end: Double
}

extension AppModel {
    /// 구간을 누르면: 그 구간 중 아직 안 읽은 부분을 맨 앞에 세운다
    func requestWave(for clip: Clip) {
        guard let source = sources.first(where: { $0.url == clip.url }), source.duration > 0 else { return }
        let url = clip.url
        if sourceWaves[url] == nil { sourceWaves[url] = SourceWave(duration: source.duration) }
        guard let wave = sourceWaves[url] else { return }
        let start = max(0, clip.start), end = min(source.duration, clip.end)
        guard end > start else { return }
        // 읽은 범위 · 이미 줄 선 범위 · 지금 읽는 범위는 빼고
        var known = wave.covered
        known += waveQueue.filter { $0.url == url }.map { $0.start...$0.end }
        if let r = waveReading, r.url == url { known.append(r.start...r.end) }
        let rest = WaveRanges.subtract(known, from: start, end)
        guard !rest.isEmpty else { return }
        waveQueue.insert(contentsOf: rest.map { WaveTask(url: url, start: $0.lowerBound, end: $0.upperBound) }, at: 0)
        waveNext()
    }

    /// 영상을 목록에서 빼거나 바꾸면 그 영상의 파형 읽기를 그만둔다
    func dropWave(_ url: URL) {
        waveQueue.removeAll { $0.url == url }
        if waveReading?.url == url { waveDropped.withLock { $0 = url } }
        sourceWaves[url] = nil
    }

    /// 썸네일을 만드는 중이거나 어느 프로젝트든 변환 중이면 쉰다
    var waveShouldRest: Bool {
        Thumbnailer.isBusy || projects.contains { $0.job?.state == .running }
    }

    /// 쉴지 다시 따져서 알려 준다 (변환 시작 · 끝, 썸네일 시작 · 끝마다)
    func waveUpdateRest() {
        let rest = waveShouldRest
        waveResting.withLock { $0 = rest }
        if !rest { waveNext() }
    }

    /// 다음 차례를 읽는다 (읽는 중이거나 쉴 때는 그대로)
    func waveNext() {
        guard waveReading == nil, !waveShouldRest, !waveQueue.isEmpty else { return }
        let task = waveQueue.removeFirst()
        guard let wave = sourceWaves[task.url] else { waveNext(); return }
        waveReading = task
        waveResting.withLock { $0 = false }
        waveDropped.withLock { $0 = nil }
        let resting = waveResting, dropped = waveDropped, url = task.url
        Waveform.read(url: task.url, start: task.start, end: task.end, scale: wave.scale,
                      stop: { resting.withLock { $0 } || dropped.withLock { $0 } == url }) { [weak self] piece in
            guard let self else { return }
            let gone = self.waveDropped.withLock { $0 } == url
            if !gone, var w = self.sourceWaves[url] {
                let last = Int((piece.readUntil * w.scale).rounded(.up))
                w.merge(first: piece.first, peak: piece.peak, rms: piece.rms, upTo: last)
                w.cover(task.start, piece.readUntil)
                self.sourceWaves[url] = w
            }
            // 중간 결과는 그리기만. 마지막(끝까지 · 멈춤 · 실패)이면 다음 차례로
            guard piece.last, self.waveReading == task else { return }
            // 쉬느라 멈췄으면 남은 부분을 맨 앞에 다시 세운다 (읽다 실패한 건 다시 하지 않음)
            if !piece.done, !gone, self.waveResting.withLock({ $0 }), piece.readUntil < task.end {
                self.waveQueue.insert(WaveTask(url: url, start: piece.readUntil, end: task.end), at: 0)
            }
            self.waveFinished()
        }
    }

    private func waveFinished() {
        waveReading = nil
        waveNext()
    }
}
