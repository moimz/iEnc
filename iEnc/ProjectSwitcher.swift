import AppKit
import SwiftUI

/// 제목 막대의 프로젝트 단추 (iSQL 서버 단추와 같은 모양). 누르면 열린 프로젝트 목록 + 새 프로젝트 · 열기 · 닫기.
/// SwiftUI Menu 는 라벨 모양을 못 다뤄서 글자 단추 + AppKit 메뉴, 메뉴 줄은 SwiftUI 로 직접 그린다 (Ai.md 12번: 맥 26 메뉴는 항목 그림을 안 그림)
struct ProjectSwitcher: View {
    @Bindable var model: AppModel
    @State private var hover = false
    /// 메뉴를 단추 바로 아래에 띄우려고 잡아 두는 단추 뒤의 NSView
    @State private var anchor = MenuAnchorBox()

    var body: some View {
        // 메뉴는 단추 동작이 끝난 뒤에 띄운다 (동작 안에서 popUp 하면 메뉴가 닫힐 때까지 화면이 안 바뀐다 — iSQL 에서 겪음)
        Button { RunLoop.main.perform(inModes: [.default]) { showMenu() } } label: {
            HStack(spacing: 7) {
                ProjectDot(project: model.current, model: model)
                Text(model.projectTitle).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Text(ProjectSummary.text(model.current, model: model)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(hover ? 0.08 : 0)))
            .background(MenuAnchor(box: anchor))
            .padding(.leading, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .fixedSize()
        .help("프로젝트 변경")
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: "열린 프로젝트"))
        for p in model.projects {
            let item = MenuAction.item(p.projectURL?.deletingPathExtension().lastPathComponent ?? "새 프로젝트") { model.switchProject(p) }
            item.view = MenuRowView(ProjectMenuRow(project: p, model: model))
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(MenuAction.item("새 프로젝트") { model.newProject() })
        menu.addItem(MenuAction.item("프로젝트 열기…") { model.chooseProject() })
        menu.addItem(MenuAction.item("현재 프로젝트 닫기") { model.closeProject() })
        // 마우스 자리와 상관없이 늘 단추 바로 아래, 왼쪽 끝을 단추에 맞춰
        if let v = anchor.view, v.window != nil {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: v.isFlipped ? v.bounds.height + 4 : -4), in: v)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
}

/// 프로젝트 상태 한 줄: "구간 3개 · 12:40 · 변환 중 45%"
enum ProjectSummary {
    static func text(_ p: ProjectState, model: AppModel) -> String {
        var parts: [String] = []
        if p.clips.isEmpty {
            parts.append("구간 없음")
        } else {
            let joined = p.encode.grouping == .joined && p.encode.videoCodec != .copy
            let total = joined ? EncodePlan.joinedLength(p.clips) : p.clips.reduce(0) { $0 + $1.length }
            parts.append("구간 \(p.clips.count)개 · \(FF.duration(total))")
        }
        if let s = status(p, model: model) { parts.append(s.text) }
        return parts.joined(separator: " · ")
    }

    /// 변환 · 저장 상태 (없으면 nil)
    static func status(_ p: ProjectState, model: AppModel) -> (text: String, color: Color)? {
        switch p.job?.state {
        case .running?: return ("변환 중 \(Int(((p.job?.progress ?? 0) * 100).rounded()))%", .blue)
        case .waiting?: return ("대기 중", .orange)
        case .failed?: return ("변환 실패", .red)
        default: break
        }
        if model.isDirty(p) { return ("저장 안 함", .secondary) }
        if p.job?.state == .finished { return ("변환 완료", .green) }
        return nil
    }
}

/// 단추 앞의 점: 변환 중(파랑) · 대기(주황) · 실패(빨강) · 저장 안 함(회색), 그 밖엔 없음
private struct ProjectDot: View {
    let project: ProjectState
    let model: AppModel

    var body: some View {
        if let s = ProjectSummary.status(project, model: model), s.color != .green {
            Circle().fill(s.color).frame(width: 9, height: 9)
        }
    }
}

/// 열린 프로젝트 메뉴의 한 줄: 첫 구간 그림 + 이름 · 상태 줄 + (지금 프로젝트면 초록 점)
private struct ProjectMenuRow: View {
    let project: ProjectState
    let model: AppModel

    var body: some View {
        HStack(spacing: 9) {
            thumbnail
            VStack(alignment: .leading, spacing: 1) {
                Text(project.projectURL?.deletingPathExtension().lastPathComponent ?? "새 프로젝트").font(.system(size: 13))
                Text(ProjectSummary.text(project, model: model)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 16)
            if project.id == model.current.id {
                Circle().fill(Color.green).frame(width: 8, height: 8).padding(.trailing, 4)
            }
        }
        .padding(.leading, 16).padding(.trailing, 14).padding(.vertical, 4)
    }

    /// 첫 구간 영상의 썸네일 (없으면 빈 상자)
    private var thumbnail: some View {
        let image = project.clips.first.flatMap { c in model.sources.first { $0.url == c.url }?.thumbnail }
        return ZStack {
            RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.6))
            if let image {
                Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "film").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 42, height: 26)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

/// 메뉴를 띄울 자리 (단추 뒤에 깔린 빈 NSView)
final class MenuAnchorBox { weak var view: NSView? }

struct MenuAnchor: NSViewRepresentable {
    let box: MenuAnchorBox
    func makeNSView(context: Context) -> NSView { let v = NSView(); box.view = v; return v }
    func updateNSView(_ v: NSView, context: Context) { box.view = v }
}

/// SwiftUI 로 그린 메뉴 항목: 마우스가 올라가면 둥근 강조, 누르면 메뉴를 닫고 항목 동작을 부른다 (iSQL 과 같음)
final class MenuRowView: NSView {
    private let host: NSHostingView<AnyView>

    init<V: View>(_ content: V) {
        host = NSHostingView(rootView: AnyView(content))
        let size = host.fittingSize
        super.init(frame: NSRect(x: 0, y: 0, width: max(size.width, 300), height: size.height))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
        autoresizingMask = [.width]
    }
    required init?(coder: NSCoder) { fatalError() }

    // 안의 SwiftUI 가 마우스를 먹지 않게
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override func draw(_ dirtyRect: NSRect) {
        guard enclosingMenuItem?.isHighlighted == true else { return }
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 6, yRadius: 6).fill()
    }

    override func mouseUp(with event: NSEvent) {
        guard let item = enclosingMenuItem, let menu = item.menu else { return }
        menu.cancelTracking()
        if let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
    }
}

/// 닫는 블록을 가진 메뉴 항목
final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }

    static func item(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem {
        let action = MenuAction(run)
        let item = NSMenuItem(title: title, action: #selector(fire), keyEquivalent: "")
        item.target = action
        item.representedObject = action   // 메뉴 항목이 살아 있는 동안 붙잡아 둔다 (target 은 약한 참조)
        return item
    }
}
