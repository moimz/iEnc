import Foundation
import Darwin
import os

/// iEnc 가 띄운 ffmpeg 목록. 앱이 끝날 때 모두 끝났는지 확인하고 나간다.
/// 맥은 부모(iEnc)가 죽어도 자식(ffmpeg)을 같이 끝내 주지 않는다 → 강제 종료 · 앱이 죽으면 ffmpeg 가 혼자 남아
/// CPU 를 다 쓰며 계속 돈다 (2026-12-14: 설치하느라 iEnc 를 끈 뒤 x265 변환이 27분째 혼자 850%).
/// 그래서 띄운 ffmpeg 를 파일(Application Support/iEnc/running.tsv)에도 적어 두고, 다음에 켤 때 남은 것을 끝낸다
enum ChildProcesses {
    private struct Entry {
        let process: Process
        /// 끝까지 못 만들면 지울 결과 파일 (변환), 없으면 nil (시험 인코딩 · 임시)
        let output: URL?
    }

    static let log = Logger(subsystem: "com.moimz.iEnc", category: "ffmpeg")
    private static let lock = NSLock()
    private static var entries: [Int32: Entry] = [:]

    private static var listFile: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("iEnc", isDirectory: true) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("running.tsv")
    }

    /// p.run() 직후에 부른다
    static func add(_ p: Process, output: URL? = nil) {
        lock.lock()
        entries[p.processIdentifier] = Entry(process: p, output: output)
        lock.unlock()
        save()
    }

    /// 끝난 뒤(terminationHandler · waitUntilExit 다음)에 부른다
    static func remove(_ p: Process) {
        lock.lock()
        entries[p.processIdentifier] = nil
        lock.unlock()
        save()
    }

    static var hasRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return entries.values.contains { $0.process.isRunning }
    }

    /// 모두 끝낸다: 멈춘 건 깨우고 SIGTERM → 최대 wait 초 기다림 → 그래도 남으면 SIGKILL
    /// (ffmpeg 는 첫 SIGTERM 에 인코더를 마저 비우느라 x265 면 수십 초 더 돈다). 다 만들지 못한 결과 파일은 지운다
    static func terminateAll(wait: TimeInterval = 1) {
        lock.lock()
        // 돌고 있는 것만 (금방 끝나 지우기 전에 적힌 것은 다 만든 파일이라 건드리지 않는다)
        let list = entries.values.filter { $0.process.isRunning }
        lock.unlock()
        log.notice("끝낼 때 남은 ffmpeg \(list.count)개")
        for e in list {
            let pid = e.process.processIdentifier
            kill(pid, SIGCONT)
            kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(wait)
        while list.contains(where: { $0.process.isRunning }), Date() < deadline { usleep(50_000) }
        for e in list where e.process.isRunning {
            log.error("ffmpeg \(e.process.processIdentifier) 가 안 끝나서 강제로 끝냄")
            kill(e.process.processIdentifier, SIGKILL)
        }
        let killDeadline = Date().addingTimeInterval(1)
        while list.contains(where: { $0.process.isRunning }), Date() < killDeadline { usleep(20_000) }
        for e in list { if let o = e.output { try? FileManager.default.removeItem(at: o) } }
        lock.lock()
        entries = [:]
        lock.unlock()
        save()
    }

    /// 앱을 켤 때: 지난번에 적어 둔 ffmpeg 중 아직 살아 있는 것(부모가 없어진 것)을 끝내고 결과 파일을 지운다
    static func cleanUpLeftovers() {
        // 목록은 바로 읽고 지운다 (이번 실행이 새로 적는 것과 섞이지 않게). 끝내기 · 기다리기는 뒤에서
        guard let file = listFile, let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: file)
        DispatchQueue.global(qos: .utility).async { stopLeftovers(text) }
    }

    private static func stopLeftovers(_ text: String) {
        for line in text.split(separator: "\n") {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 2, let pid = Int32(cols[0]) else { continue }
            // 같은 번호를 다른 프로그램이 받았을 수 있다 → 실행 파일 경로가 같고 부모가 없어졌을 때만
            guard executablePath(pid) == cols[1], parentPID(pid) == 1 else { continue }
            log.notice("지난번에 남은 ffmpeg \(pid) 끝냄")
            kill(pid, SIGCONT)
            kill(pid, SIGTERM)
            var n = 0
            while kill(pid, 0) == 0, n < 20 { usleep(50_000); n += 1 }
            if kill(pid, 0) == 0 { kill(pid, SIGKILL); usleep(200_000) }
            if cols.count >= 3, !cols[2].isEmpty { try? FileManager.default.removeItem(atPath: cols[2]) }
        }
    }

    private static func save() {
        guard let file = listFile else { return }
        lock.lock()
        let lines = entries.map { pid, e in
            "\(pid)\t\(e.process.executableURL?.path ?? "")\t\(e.output?.path ?? "")"
        }
        lock.unlock()
        if lines.isEmpty {
            try? FileManager.default.removeItem(at: file)
        } else {
            try? (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        }
    }

    private static func executablePath(_ pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    private static func parentPID(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(info.pbi_ppid)
    }
}
