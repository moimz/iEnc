import AppKit
import os
import UniformTypeIdentifiers

/// 프로젝트 파일 (.ienc): 영상 경로 · 구간 · 인코딩 설정 · 전환 효과를 글자(JSON)로 저장한다. 영상 자체·파형·썸네일은 넣지 않는다.
/// macOS 에는 JSON 이 아니라 iEnc 만 여는 일반 데이터 파일(com.moimz.iEnc.project)로 알린다 — 텍스트 편집기로 열어 깨뜨리지 않게.
/// 값은 화면 글자가 아니라 고정 키(enum 의 case 이름)로 적는다 — 화면 글자를 바꿔도 옛 파일이 열리게 (Ai.md 12번)
struct ProjectFile: Codable {
    var format = "iEnc"
    var version = 1
    var sources: [SourceEntry] = []
    var clips: [ClipEntry] = []
    var encode: [String: String] = [:]
    var subtitleEnabled: Bool?
    var subtitleMode: String?
    /// 고른 구간 (번호)
    var selected: Int?

    struct SourceEntry: Codable {
        var path: String
        /// 같은 파일인지 확인용 (다시 찾을 때)
        var size: Int64?
        var duration: Double?
    }

    struct ClipEntry: Codable {
        var source: Int
        var start: Double
        var end: Double
        var gain: Double?
        /// nil = 모두
        var audioTracks: [Int]?
        var subtitleTracks: [Int]?
        var externalSubtitle: String?
        var transition: TransitionEntry?
    }

    struct TransitionEntry: Codable {
        var audio: String
        var video: String
        var audioDuration: Double
        var videoDuration: Double
        var linked: Bool
    }
}

extension UTType {
    /// iEnc 프로젝트 (Support/Info.plist 의 UTExportedTypeDeclarations)
    static let iencProject = UTType(exportedAs: "com.moimz.iEnc.project", conformingTo: .data)
}

// MARK: - 인코딩 설정 ↔ 프로젝트 값 (case 이름으로)

extension EncodeSettings {
    var projectValues: [String: String] {
        [
            "videoCodec": "\(videoCodec)", "rateMode": "\(rateMode)", "quality": "\(quality)", "crf": "\(crf)",
            "preset": "\(preset)", "hwPriority": "\(hwPriority)", "bitrate": "\(bitrate)", "resolution": "\(resolution)", "fit": "\(fit)",
            "frameRate": "\(frameRate)", "tenBit": "\(tenBit)", "deinterlace": "\(deinterlace)",
            "audioCodec": "\(audioCodec)", "audioBitrate": "\(audioBitrate)", "channels": "\(channels)",
            "normalizeLoudness": "\(normalizeLoudness)", "smoothCuts": "\(smoothCuts)",
            "container": "\(container)", "grouping": "\(grouping)", "keepMetadata": "\(keepMetadata)",
        ]
    }

    /// 없는 값·모르는 값은 지금 값을 그대로 둔다 (옛 파일·새 항목)
    mutating func apply(_ d: [String: String]) {
        func pick<E: CaseIterable>(_ key: String, _ value: inout E) {
            if let s = d[key], let v = E.allCases.first(where: { "\($0)" == s }) { value = v }
        }
        func number(_ key: String, _ value: inout Double) { if let s = d[key], let v = Double(s) { value = v } }
        func flag(_ key: String, _ value: inout Bool) { if let s = d[key], let v = Bool(s) { value = v } }
        pick("videoCodec", &videoCodec); pick("rateMode", &rateMode); number("quality", &quality); number("crf", &crf)
        pick("preset", &preset); pick("hwPriority", &hwPriority); number("bitrate", &bitrate); pick("resolution", &resolution); pick("fit", &fit)
        pick("frameRate", &frameRate); flag("tenBit", &tenBit); pick("deinterlace", &deinterlace)
        pick("audioCodec", &audioCodec)
        if let s = d["audioBitrate"], let v = Int(s) { audioBitrate = v }
        pick("channels", &channels); flag("normalizeLoudness", &normalizeLoudness); flag("smoothCuts", &smoothCuts)
        pick("container", &container); pick("grouping", &grouping); flag("keepMetadata", &keepMetadata)
    }
}

// MARK: - 저장 · 열기

extension AppModel {
    /// 지금 상태를 프로젝트 파일 내용으로 (키 순서 고정 — 바뀐 것이 있는지 비교에도 쓴다)
    /// p 를 주면 그 프로젝트, 아니면 지금 프로젝트 (그리는 도중에도 부르므로 상태를 바꾸지 않는다)
    func projectData(_ project: ProjectState? = nil) -> Data {
        let p = project ?? current
        var file = ProjectFile()
        let used = sources.filter { s in p.clips.contains { $0.url == s.url } }
        file.sources = used.map { s in
            .init(path: s.url.path, size: fileSize(s.url), duration: s.duration > 0 ? s.duration : nil)
        }
        file.clips = p.clips.compactMap { c in
            guard let i = used.firstIndex(where: { $0.url == c.url }) else { return nil }
            let sub = p.clipSubtitles[c.id]
            let t = c.transition
            return .init(source: i, start: c.start, end: c.end, gain: c.gain == 0 ? nil : c.gain, audioTracks: c.audioTracks,
                         subtitleTracks: sub?.tracks, externalSubtitle: sub?.external?.path,
                         transition: t.isNone && t.audioDuration == 1 && t.videoDuration == 1 && t.linked ? nil
                             : .init(audio: t.audio.rawValue, video: t.video.rawValue, audioDuration: t.audioDuration,
                                     videoDuration: t.videoDuration, linked: t.linked))
        }
        file.encode = p.encode.projectValues
        file.subtitleEnabled = p.subtitle.enabled
        file.subtitleMode = "\(p.subtitle.mode)"
        file.selected = p.selectedClipID.flatMap { id in p.clips.firstIndex { $0.id == id } }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(file)) ?? Data()
    }

    /// 영상 파일 크기 (한 번 재면 기억 — 그릴 때마다 NAS 를 읽지 않게)
    func fileSize(_ url: URL) -> Int64? {
        if let size = sourceSizes[url] { return size }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil else { return nil }
        sourceSizes[url] = size
        return size
    }

    /// 저장하지 않은 변경이 있는지 (영상·구간이 없는 빈 새 프로젝트는 아님)
    var isDirty: Bool {
        if projectURL == nil && clips.isEmpty { return false }
        return projectData() != savedData
    }

    /// 창 제목: 프로젝트 이름 (저장 전엔 "새 프로젝트")
    var projectTitle: String { projectURL?.deletingPathExtension().lastPathComponent ?? "새 프로젝트" }

    /// 파일 › 저장 (⌘S) / 다른 이름으로 저장 (⇧⌘S). 끝나면 done(true)
    func saveProject(as saveAs: Bool = false, done: ((Bool) -> Void)? = nil) {
        // done?(write(...)) 로 쓰면 done 이 없을 때(메뉴 저장) write 자체가 실행되지 않는다 → 먼저 쓰고 알린다
        if let url = projectURL, !saveAs {
            let ok = write(to: url)
            done?(ok)
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.iencProject]
        panel.nameFieldStringValue = (projectURL?.deletingPathExtension().lastPathComponent
            ?? sources.first?.url.deletingPathExtension().lastPathComponent ?? "새 프로젝트") + ".ienc"
        if let dir = projectURL?.deletingLastPathComponent() ?? sources.first?.url.deletingLastPathComponent() {
            panel.directoryURL = dir
        }
        // 창에 붙는 시트(beginSheetModal)로 띄우면 [저장] 을 눌러도 끝 처리가 불리지 않는 일이 있어서(macOS 27, 취소만 불림)
        // 프로젝트 열기처럼 앱 전체 창(runModal)으로 띄운다
        Self.log.notice("저장 창 열기")
        let response = panel.runModal()
        guard response == .OK, let url = panel.url else {
            Self.log.notice("저장 창 닫힘: 저장 안 함 (\(response.rawValue))")
            done?(false)
            return
        }
        Self.log.notice("저장 위치 \(url.path, privacy: .public)")
        let ok = write(to: url)
        done?(ok)
    }

    static let log = Logger(subsystem: "com.moimz.iEnc", category: "project")

    /// 저장 실패는 AppKit 안내로 바로 띄운다 (SwiftUI 안내는 저장 창이 내려가는 중이면 안 뜰 수 있다)
    private func showSaveError(_ message: String, detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        if let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.attachedSheet == nil }) {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    /// (시험용 -saveto 도 이걸 쓴다)
    @discardableResult
    func write(to url: URL) -> Bool {
        let data = projectData()
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            Self.log.error("프로젝트 저장 실패 \(url.path, privacy: .public): \(String(describing: error), privacy: .public)")
            showSaveError("프로젝트를 저장하지 못했습니다.", detail: "\(url.path)\n\(error.localizedDescription)")
            return false
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            Self.log.error("프로젝트 저장 뒤 파일 없음 \(url.path, privacy: .public)")
            showSaveError("프로젝트 파일이 만들어지지 않았습니다.", detail: url.path)
            return false
        }
        Self.log.notice("프로젝트 저장 \(url.path, privacy: .public) \(data.count)바이트")
        projectURL = url
        savedData = data
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
        return true
    }

    /// 파일 › 프로젝트 열기… (⇧⌘O): 파일 고르기
    func chooseProject() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.iencProject]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openProject(url)
    }

    /// Finder 에서 연 .ienc · 최근 프로젝트 · 프로젝트 열기: 이미 열려 있으면 그 프로젝트로, 아니면 새로 연다
    /// (지금 프로젝트가 비어 있으면 그 자리에)
    func openProject(_ url: URL) {
        if let open = projects.first(where: { $0.projectURL?.standardizedFileURL == url.standardizedFileURL }) {
            switchProject(open)
            return
        }
        loadProject(url)
    }

    /// 파일을 읽어 지금 프로젝트를 바꾼다. 깨진 파일은 반쯤 열지 않고 알린다 (저장해서 더 망가뜨리지 않게)
    func loadProject(_ url: URL) {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(ProjectFile.self, from: data), file.format == "iEnc" else {
            projectError = "프로젝트 파일을 읽을 수 없습니다.\n\(url.lastPathComponent) 가 손상되었거나 iEnc 프로젝트가 아닙니다."
            return
        }
        guard file.version <= 1 else {
            projectError = "이 프로젝트는 더 새 버전의 iEnc 로 만들었습니다. iEnc 를 업데이트한 뒤 여세요."
            return
        }
        // 지금 프로젝트가 비어 있고 변환도 안 하면 그 자리에, 아니면 새 프로젝트를 더해 그쪽으로
        if !(current.isEmpty && current.job == nil) {
            let p = ProjectState(encode: encode)
            projects.append(p)
            switchProject(p)
        }
        clearCurrent()
        encode.apply(file.encode)
        subtitle.enabled = file.subtitleEnabled ?? false
        subtitle.mode = SubtitleDraft.Mode.allCases.first { "\($0)" == file.subtitleMode } ?? .track
        let projectDir = url.deletingLastPathComponent()
        var urls: [URL] = []
        for entry in file.sources {
            let original = URL(fileURLWithPath: entry.path)
            let found = FileManager.default.fileExists(atPath: original.path) ? original : relink(entry, near: projectDir)
            let u = found ?? original
            urls.append(u)
            guard !sources.contains(where: { $0.url == u }) else { continue }
            var source = Source(url: u)
            if let d = entry.duration { source.duration = d }
            if let size = entry.size { sourceSizes[u] = size }
            if found == nil {
                source.missing = true
                source.thumbnailTried = true
            }
            sources.append(source)
            if found != nil { loadMeta(u); preload(u) }
        }
        for entry in file.clips where urls.indices.contains(entry.source) {
            var clip = Clip(url: urls[entry.source], start: entry.start, end: entry.end)
            clip.gain = entry.gain ?? 0
            clip.audioTracks = entry.audioTracks
            if let t = entry.transition {
                clip.transition = Transition(audio: .init(rawValue: t.audio) ?? .none, video: .init(rawValue: t.video) ?? .none,
                                             audioDuration: t.audioDuration, videoDuration: t.videoDuration, linked: t.linked)
            }
            clips.append(clip)
            if entry.subtitleTracks != nil || entry.externalSubtitle != nil {
                clipSubtitles[clip.id] = ClipSubtitle(tracks: entry.subtitleTracks, external: entry.externalSubtitle.map { URL(fileURLWithPath: $0) })
            }
        }
        projectURL = url
        savedData = projectData()
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
        if let n = file.selected, clips.indices.contains(n), !isMissing(clips[n].url) {
            selectedClipID = clips[n].id
        } else if let first = sources.first(where: { s in !s.missing && clips.contains { $0.url == s.url } }) {
            open(first.url)
        } else {
            closeSource()
        }
        let missing = sources.filter { s in s.missing && clips.contains { $0.url == s.url } }.count
        if missing > 0 {
            projectError = "영상 \(missing)개를 찾을 수 없습니다.\n목록에서 \"영상 없음\" 영상을 오른쪽 클릭해 영상 교체…로 다른 파일을 지정하세요. 구간 정보는 그대로 남아 있습니다."
        }
    }

    // MARK: 열린 프로젝트 (제목 막대 프로젝트 단추)

    /// 프로젝트 p 에 저장 안 한 변경이 있는지
    func isDirty(_ p: ProjectState) -> Bool {
        if p.projectURL == nil && p.clips.isEmpty { return false }
        return projectData(p) != p.savedData
    }

    /// 다른 프로젝트로 바꾼다: 보던 영상·구간은 기억해 두고, 그 프로젝트에서 고르던 구간(없으면 보던 영상)을 다시 연다
    func switchProject(_ p: ProjectState) {
        guard p.id != currentProjectID, projects.contains(where: { $0.id == p.id }) else { return }
        if isPlaying { pause() }
        if let url { current.lastView = (url, inPoint, outPoint, position) }
        currentProjectID = p.id
        if let id = p.selectedClipID, let c = p.clips.first(where: { $0.id == id }), !isMissing(c.url) {
            load(id)
        } else if let v = p.lastView, sources.contains(where: { $0.url == v.url && !$0.missing }) {
            if v.url == url && duration > 0 {
                inPoint = v.inPoint
                outPoint = v.outPoint
                seek(v.position)
            } else {
                open(v.url, range: (v.inPoint, v.outPoint))
            }
        } else {
            closeSource()
        }
        updateEstimate()
    }

    /// 파일 › 새 프로젝트 (⌘N): 새 프로젝트를 더해 그쪽으로 (지금 프로젝트가 비어 있으면 그대로). 인코딩 설정은 이어받는다
    func newProject() {
        guard !(current.isEmpty && current.job == nil) else { return }
        let p = ProjectState(encode: encode)
        projects.append(p)
        switchProject(p)
    }

    /// 지금 프로젝트를 비운다 (영상 목록은 그대로 — 모든 프로젝트가 같이 쓴다)
    func clearCurrent() {
        for c in clips { laneImages[c.id] = nil; laneMakers[c.id] = nil; laneKeys[c.id] = nil }
        let p = current
        p.clips = []
        p.clipSubtitles = [:]
        p.job = nil
        p.estimate = nil
        p.projectURL = nil
        p.savedData = nil
        p.clampOverflow = false
        p.selectedClipID = nil
        p.cutTracks = nil
        p.lastView = nil
    }

    /// 프로젝트 닫기: 변환 중이면 취소할지, 저장 안 했으면 저장할지 묻고 닫는다. 마지막 하나면 빈 새 프로젝트로
    func closeProject() {
        let p = current
        let close = { [weak self] in
            guard let self else { return }
            p.job?.cancel()
            guard let i = self.projects.firstIndex(where: { $0.id == p.id }) else { return }
            if self.projects.count == 1 {
                self.closeSource()
                self.clearCurrent()
                return
            }
            let next = self.projects[i == self.projects.count - 1 ? i - 1 : i + 1]
            self.switchProject(next)
            self.projects.remove(at: i)
        }
        let ask = { [weak self] in self?.confirmDiscard(then: close) }
        guard let job = p.job, job.state == .running || job.state == .waiting else { ask(); return }
        let alert = NSAlert()
        alert.messageText = "\(projectTitle)의 변환을 취소하고 닫을까요?"
        alert.informativeText = "만들던 파일은 지워집니다."
        alert.addButton(withTitle: "변환 취소 후 닫기")
        alert.addButton(withTitle: "취소")
        let handle: (NSApplication.ModalResponse) -> Void = { if $0 == .alertFirstButtonReturn { ask() } }
        if let window = NSApp.keyWindow { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    /// 앱을 끌 때: 저장 안 한 프로젝트마다 차례로 그 프로젝트로 바꿔 묻는다. 하나라도 취소하면 cancelled
    func confirmDiscardAll(then done: @escaping () -> Void, cancelled: @escaping () -> Void) {
        let dirty = projects.filter { isDirty($0) }
        func step(_ i: Int) {
            guard i < dirty.count else { done(); return }
            switchProject(dirty[i])
            // 다음 질문은 이 안내가 다 내려간 다음에 (완료 처리 안에서 바로 띄우면 안 떠서 창만 막힌 채 멈췄다 — 2026-12-14 사용자)
            confirmDiscard(then: { DispatchQueue.main.async { step(i + 1) } }, cancelled: cancelled)
        }
        step(0)
    }

    /// 다른 프로젝트가 변환 중인지 (그러면 새 변환은 기다린다)
    var otherEncoding: Bool { projects.contains { $0.id != currentProjectID && $0.job?.state == .running } }

    /// 변환이 하나 끝나면 기다리던 다음 프로젝트의 변환을 시작한다 (목록 순서대로)
    func startNextWaiting() {
        guard !projects.contains(where: { $0.job?.state == .running }),
              let next = projects.first(where: { $0.job?.state == .waiting })?.job else { return }
        next.start()
    }

    func isMissing(_ url: URL) -> Bool { sources.first { $0.url == url }?.missing == true }

    /// 경로에 없는 영상을 다시 찾는다: 프로젝트 파일 폴더(두 단계 아래까지)와 다른 /Volumes 에서 같은 이름 (크기를 알면 크기도 같아야)
    private func relink(_ entry: ProjectFile.SourceEntry, near dir: URL) -> URL? {
        let name = (entry.path as NSString).lastPathComponent
        let fm = FileManager.default
        func ok(_ u: URL) -> Bool {
            guard fm.fileExists(atPath: u.path) else { return false }
            guard let size = entry.size else { return true }
            return (try? fm.attributesOfItem(atPath: u.path)[.size] as? Int64) == size
        }
        // 1) 프로젝트 파일 옆 · 아래 폴더 (영상과 프로젝트를 같은 폴더째 옮긴 경우)
        if let walker = fm.enumerator(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            for case let u as URL in walker {
                if walker.level > 2 { walker.skipDescendants(); continue }
                if u.lastPathComponent == name, ok(u) { return u }
            }
        }
        // 2) NAS 연결 이름이 바뀐 경우: /Volumes/옛이름/나머지 → /Volumes/다른이름/나머지
        let parts = entry.path.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count > 2, parts[0] == "Volumes", let volumes = try? fm.contentsOfDirectory(atPath: "/Volumes") {
            let rest = parts.dropFirst(2).joined(separator: "/")
            for v in volumes {
                let u = URL(fileURLWithPath: "/Volumes/\(v)/\(rest)")
                if ok(u) { return u }
            }
        }
        return nil
    }

    /// 저장 안 한 변경이 있으면 저장할지 묻고 나서 action. 취소하거나 저장을 못 하면 cancelled
    func confirmDiscard(then action: @escaping () -> Void, cancelled: (() -> Void)? = nil) {
        guard isDirty else { action(); return }
        let alert = NSAlert()
        alert.messageText = "\(projectTitle)의 변경 사항을 저장할까요?"
        alert.informativeText = "저장하지 않으면 변경 사항이 사라집니다."
        alert.addButton(withTitle: "저장")
        alert.addButton(withTitle: "저장 안 함")
        alert.addButton(withTitle: "취소")
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            switch r {
            case .alertFirstButtonReturn: self?.saveProject { if $0 { action() } else { cancelled?() } }
            case .alertSecondButtonReturn: action()
            default: cancelled?()
            }
        }
        if let window = NSApp.keyWindow { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    // MARK: 영상 교체

    /// 목록의 영상을 다른 파일로 바꾼다. 그 영상의 구간은 시작·끝 값을 그대로 둔 채 새 파일을 가리킨다
    /// (새 영상이 짧아 넘치는 구간도 값은 고치지 않고 표시만 — 원래 영상으로 다시 바꾸면 그대로 돌아온다)
    func replaceSource(_ source: Source, with newURL: URL) {
        guard newURL != source.url, let i = sources.firstIndex(where: { $0.id == source.id }) else { return }
        let old = source.url
        let wasOpen = url == old
        if wasOpen { newSource() }
        // 이미 목록에 있는 파일로 바꾸면 그 줄로 합친다
        if sources.contains(where: { $0.url == newURL }) {
            sources.remove(at: i)
        } else {
            sources[i] = Source(url: newURL)
        }
        for k in clips.indices where clips[k].url == old {
            clips[k].url = newURL
            laneImages[clips[k].id] = nil
            laneMakers[clips[k].id] = nil
            laneKeys[clips[k].id] = nil
        }
        dropWave(old)
        metas[old] = nil
        pendingReplaceCheck = newURL
        loadMeta(newURL)
        preload(newURL)
        if wasOpen {
            if let id = selectedClipID, let c = clips.first(where: { $0.id == id }) { open(c.url, range: (c.start, c.end)) } else { open(newURL) }
        }
    }

    /// 교체한 영상의 길이를 알게 되면: 넘치는 구간이 있으면 알린다 (sourceOpened 에서)
    func checkReplacedLength(_ url: URL, duration: Double) {
        guard pendingReplaceCheck == url else { return }
        pendingReplaceCheck = nil
        let over = clips.filter { $0.url == url && $0.end > duration + 0.05 }.count
        if over > 0 {
            projectError = "구간 \(over)개가 새 영상의 길이(\(FF.clock(duration)))를 넘습니다.\n구간 정보는 그대로 두고 넘치는 부분은 타임라인에 표시합니다."
        }
    }

    /// 구간이 영상보다 얼마나 긴지 (0 = 안 넘침, 길이를 모르면 0)
    func overflow(of clip: Clip) -> Double {
        guard let d = sources.first(where: { $0.url == clip.url })?.duration, d > 0 else { return 0 }
        return max(0, clip.end - max(clip.start, d))
    }

    /// 변환에 넘길 구간 ("영상 범위만 변환"을 골랐으면 넘치는 부분을 잘라 낸 것)
    var encodeClips: [Clip] { clampOverflow ? clampedClips() : clips }

    /// 프로젝트 때문에 변환할 수 없는 까닭 (영상 없음, 영상 길이를 넘는 구간). 넘침은 "영상 범위만 변환"으로 풀 수 있다
    var projectBlocking: (text: String, canClamp: Bool)? {
        let missing = clips.filter { isMissing($0.url) }.count
        if missing > 0 { return ("영상을 찾을 수 없는 구간이 \(missing)개 있습니다. 목록에서 영상을 교체하세요.", false) }
        let over = clips.filter { overflow(of: $0) > 0.05 }.count
        if over > 0 && !clampOverflow { return ("구간 \(over)개가 영상 길이를 넘습니다.", true) }
        return nil
    }

    /// 변환에 넘길 구간: 영상 길이를 넘는 부분을 잘라 낸다 (저장된 구간 값은 그대로). 영상 밖으로 완전히 벗어난 구간은 뺀다
    func clampedClips() -> [Clip] {
        clips.compactMap { c in
            guard let d = sources.first(where: { $0.url == c.url })?.duration, d > 0, c.end > d else { return c }
            guard c.start < d - 0.05 else { return nil }
            var x = c
            x.end = d
            return x
        }
    }
}

