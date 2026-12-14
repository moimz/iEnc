import SwiftUI

@main
struct iEncApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    /// 창이 하나라 모델도 하나: 창과 메뉴(새 프로젝트·저장…)가 같이 쓴다.
    /// (메뉴가 FocusedValue 로 찾으면 앱이 앞에 오기 전엔 비어 있어 저장이 꺼져 있었다, 2026-12-12)
    @State private var model = AppModel()
    init() {
        SaveLocation.migrate()
        // 자막 글꼴(나눔·마루부리): 이 앱에서만 쓰게 등록 (설정 › 자막)
        SubtitleFont.registerBundled()
        // 자동 업데이트: 하루 한 번 GitHub 최신 릴리즈의 appcast.xml 확인 (디버그 빌드는 안 함)
        _ = Updater.shared
    }

    var body: some Scene {
        // 단일 창: iEnc 는 창 하나에 프로젝트 하나. 창 그룹(WindowGroup)이면 .ienc 를 문서로 등록한 뒤
        // 열기 요청마다 빈 "새 프로젝트" 창이 생기고 다음 실행 때 복원되며 쌓였다 (2026-12-12)
        Window("iEnc", id: "main") {
            // 왼쪽 사이드바 210 · 본문 최소 500 · 인코딩 사이드바 310 (양쪽 사이드바는 폭 고정, 줄고 느는 건 본문만)
            ContentView(model: model)
                .frame(minWidth: 1030, minHeight: 640)
        }
        .defaultSize(width: 1560, height: 880)
        .commands {
            // 저장하지 않는 앱: 새 창 대신 "새 프로젝트" 로 모두 비운다
            CommandGroup(replacing: .newItem) {
                NewProjectButton(model: model)
            }
            CommandGroup(replacing: .saveItem) {
                SaveProjectButtons(model: model)
            }
            // iEnc에 관하여: 기본 정보 창 대신 직접 만든 창 (오픈소스 고지, iRayer 와 같은 모양)
            CommandGroup(replacing: .appInfo) {
                AboutMenuButton()
                // 자동 업데이트 (Sparkle)
                UpdateMenuButton()
            }
            // 도움말: GitHub 페이지 · 문제 신고… (도움말 책이 없어 기본 항목은 뺀다)
            CommandGroup(replacing: .help) {
                HelpMenuButtons()
            }
        }

        // iEnc 정보 창
        Window("iEnc 정보", id: AboutView.windowID) {
            AboutView()
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .restorationBehavior(.disabled)
        .defaultPosition(.center)

        settings
    }

    /// 설정 창 (⌘,)
    var settings: some Scene {
        Settings { SettingsView() }
    }

    /// "0.1 (빌드 3 · abc1234)" (Ai.md "앱 안의 버전 표시")
    static var versionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let commit = info["IEncCommit"] as? String ?? "?"
        return "\(version) (빌드 \(build) · \(commit))"
    }
}


/// Finder "다음으로 열기"·Dock 에 끌어 놓기로 온 파일을 받는다. 여러 개를 고르면 한 번에 온다
/// (SwiftUI onOpenURL 은 앱이 꺼진 상태에서 여러 파일을 열면 첫 파일만 받았다, 2026-11-27)
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 창의 모델 (끌 때 저장 안 한 변경을 묻는다)
    static weak var model: AppModel?

    func application(_ application: NSApplication, open urls: [URL]) {
        OpenInbox.shared.put(urls.filter(\.isFileURL))
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = Self.model else { return .terminateNow }
        let encoding = model.projects.contains { p in
            if case .running = p.job?.state { return true }
            if case .waiting = p.job?.state { return true }
            return false
        }
        // 변환 중이면 먼저 묻는다: 끝내면 ffmpeg 를 끝내고 만들던 파일은 지운다 (예전엔 묻지도 않고 나가 ffmpeg 가 혼자 남았다)
        if encoding {
            let alert = NSAlert()
            alert.messageText = "변환 중입니다. 변환을 취소하고 끝낼까요?"
            alert.informativeText = "만들던 영상 파일은 지웁니다."
            alert.addButton(withTitle: "변환 취소하고 끝내기")
            alert.addButton(withTitle: "취소")
            let handle: (NSApplication.ModalResponse) -> Void = { r in
                guard r == .alertFirstButtonReturn else { NSApp.reply(toApplicationShouldTerminate: false); return }
                for p in model.projects { p.job?.cancel() }
                // 이 안내가 다 내려간 다음에 저장 확인을 띄운다 (내려가는 중엔 다음 안내가 안 뜬다)
                DispatchQueue.main.async { Self.askDirty(model) }
            }
            if let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.attachedSheet == nil }) {
                alert.beginSheetModal(for: window, completionHandler: handle)
            } else {
                handle(alert.runModal())
            }
            return .terminateLater
        }
        guard model.projects.contains(where: { model.isDirty($0) }) else { return .terminateNow }
        askDirty(model)
        return .terminateLater
    }

    /// 고른 단추대로 답한다: 저장(성공)·저장 안 함 → 끝냄, 취소·저장 실패 → 안 끝냄
    /// (예전엔 창을 띄우자마자 "아직 바뀐 게 있으니 취소"로 먼저 답해 버려, 저장 안 함을 눌러도 안 꺼졌다 — 2026-12-12 사용자)
    /// 저장 안 한 프로젝트마다 차례로 묻는다
    private static func askDirty(_ model: AppModel) {
        guard model.projects.contains(where: { model.isDirty($0) }) else {
            NSApp.reply(toApplicationShouldTerminate: true)
            return
        }
        model.confirmDiscardAll(then: { NSApp.reply(toApplicationShouldTerminate: true) },
                                cancelled: { NSApp.reply(toApplicationShouldTerminate: false) })
    }

    private func askDirty(_ model: AppModel) { Self.askDirty(model) }

    /// 나가기 직전: 띄운 ffmpeg 가 모두 끝났는지 확인 (남은 건 끝내고, 1초 안에 안 끝나면 강제로)
    func applicationWillTerminate(_ notification: Notification) {
        ChildProcesses.terminateAll(wait: 1)
    }

    /// 켤 때: 지난번에 앱이 강제로 꺼지거나 죽어서 혼자 남은 ffmpeg 를 끝낸다
    func applicationDidFinishLaunching(_ notification: Notification) {
        ChildProcesses.cleanUpLeftovers()
        DockProgress.shared.start()
    }
}

/// 받아 둔 파일. 창(ContentView)이 뜨면 가져가 영상 불러오기와 같게 연다
@Observable
final class OpenInbox {
    static let shared = OpenInbox()
    private var urls: [URL] = []
    /// 바뀌면 창이 가져가도록 알리는 번호
    private(set) var count = 0

    func put(_ new: [URL]) {
        guard !new.isEmpty else { return }
        urls += new
        count += 1
    }

    func take() -> [URL] {
        defer { urls = [] }
        return urls
    }
}

/// 설정 창 (⌘,): 위쪽 탭으로 나눈다 (iRayer 와 같은 모양): 일반 · 자막 · 파일 연결
struct SettingsView: View {
    // 시험용: -settings -subtab 으로 자막 탭을 바로 연다
    @State private var tab = ProcessInfo.processInfo.arguments.contains("-subtab") ? "subtitle" : (ProcessInfo.processInfo.arguments.contains("-filetab") ? "files" : "general")

    var body: some View {
        TabView(selection: $tab) {
            Tab("일반", systemImage: "gearshape", value: "general") { GeneralSettings() }
            Tab("자막", systemImage: "captions.bubble", value: "subtitle") { SubtitleStyleSettings() }
            Tab("파일 연결", systemImage: "doc.badge.arrow.up", value: "files") { FileAssociationSettings() }
        }
        .frame(width: 520, height: 700)
        .background(SettingsWindowStyler())
    }
}

/// 설정 창(NSWindow)을 직접 다듬는다 (iRayer·iSQL 과 같은 방법).
/// 맥 26 SwiftUI 설정 창은 내용이 탭줄 밑까지 깔려(fullSizeContentView) 창이 활성이면 탭줄 띠가 안 보인다
private struct SettingsWindowStyler: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async {
                window.styleMask.remove(.fullSizeContentView)
                window.titlebarAppearsTransparent = false
                window.titlebarSeparatorStyle = .line
                window.toolbarStyle = .preference
            }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}

/// 일반 탭: 저장 위치 · 파일 이름 규칙 · CPU 사용량 · 미리보기 디코딩 · 버전
private struct GeneralSettings: View {
    @AppStorage("hardwareDecoding") private var hardware = false
    @AppStorage("cpuLimit") private var cpuLimit: Double = 1
    @AppStorage("saveLocation") private var location = SaveLocation.source
    @AppStorage("saveFolder") private var folder = ""
    @AppStorage(FileNameTemplate.key) private var template = FileNameTemplate.defaultValue
    @State private var choosingFolder = false

    var body: some View {
        Form {
            // 칸 설명은 footer 에 글꼴·색 없이 (Ai.md "설정 창 공통")
            Section {
                Picker("기본 저장 위치", selection: $location) {
                    ForEach(SaveLocation.allCases) { Text($0.label).tag($0) }
                }
                if location == .folder {
                    LabeledContent("폴더") {
                        HStack {
                            Text(folder.isEmpty ? "고르지 않음" : (folder as NSString).abbreviatingWithTildeInPath)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(folder.isEmpty ? .secondary : .primary)
                            Button("선택…") { choosingFolder = true }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    TextField("파일 이름", text: $template)
                    HStack(spacing: 4) {
                        ForEach(FileNameTemplate.tokens, id: \.0) { token, about in
                            Button(token) { template += token }
                                .controlSize(.small)
                                .help(about)
                        }
                        Spacer()
                        Button("기본값") { template = FileNameTemplate.defaultValue }
                            .controlSize(.small)
                    }
                }
            } header: {
                Text("저장")
            } footer: {
                Text("예: " + FileNameTemplate.render(template, name: "나의동영상", number: 1, start: 1834.5) + ".mp4")
            }
            Section {
                Picker("CPU 사용량", selection: $cpuLimit) {
                    Text("최대").tag(1.0)
                    Text("절반").tag(0.5)
                    Text("적게 (4분의 1)").tag(0.25)
                }
            } header: {
                Text("변환")
            } footer: {
                Text("인코딩할 때 사용할 CPU 스레드 수를 설정합니다. 하드웨어 인코딩에는 영향이 없고, CPU 인코딩(x265·x264)의 변환 속도에 영향을 줍니다.")
            }
            Section {
                Toggle("하드웨어 디코딩 (VideoToolbox)", isOn: $hardware)
            } header: {
                Text("미리보기")
            } footer: {
                Text("기본적으로 탐색 속도 향상을 위해 소프트웨어 디코딩을 사용합니다. 다만 AV1 같이 소프트웨어 디코딩이 되지 않는 형식은 항상 하드웨어 디코딩을 사용합니다.")
            }
            // 버전 · 업데이트 확인 · 자동 확인 (Sparkle)
            UpdateSection()
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { folder = url.path }
        }
    }
}

/// 파일 › 새 프로젝트 (⌘N) · 프로젝트 열기… · 최근 프로젝트
private struct NewProjectButton: View {
    var model: AppModel?

    var body: some View {
        Button("새 프로젝트") { model?.newProject() }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(model == nil)
        Button("프로젝트 열기…") { model?.chooseProject() }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(model == nil)
        Menu("최근 프로젝트") {
            ForEach(NSDocumentController.shared.recentDocumentURLs, id: \.self) { url in
                Button(url.deletingPathExtension().lastPathComponent) { model?.openProject(url) }
            }
            if !NSDocumentController.shared.recentDocumentURLs.isEmpty {
                Divider()
                Button("목록 삭제") { NSDocumentController.shared.clearRecentDocuments(nil) }
            }
        }
        .disabled(model == nil)
        // ⌘W 는 창 닫기라 단축키 없이 (제목 막대 프로젝트 단추에도 있음)
        Button("프로젝트 닫기") { model?.closeProject() }
            .disabled(model == nil || (model?.projects.count == 1 && model?.isEmptyProject == true))
    }
}

/// 파일 › 저장 (⌘S) · 다른 이름으로 저장… (⇧⌘S)
private struct SaveProjectButtons: View {
    var model: AppModel?

    var body: some View {
        Button("저장") { model?.saveProject() }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(model == nil || model?.isEmptyProject == true)
        Button("다른 이름으로 저장…") { model?.saveProject(as: true) }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(model == nil || model?.isEmptyProject == true)
    }
}

extension FocusedValues {
    @Entry var appModel: AppModel?
}
