import Foundation

/// フックディレクトリにある 1 ファイル。有効 = 実行ビットが立っている
struct HookScript: Equatable {
    let url: URL
    let isEnabled: Bool
    var name: String { url.lastPathComponent }
}

enum HookOutcome: Equatable {
    case exited(Int32)
    case launchFailed(String)

    var isSuccess: Bool { self == .exited(0) }
}

/// 直近の実行結果。アプリを起動してからの分だけ持つ (永続化しない)
struct HookRun: Equatable {
    let at: Date
    let outcome: HookOutcome
}

// モード遷移フック: ~/.config/awayview/hooks/<name>.d/ の実行可能ファイルを
// 名前順に全実行 (run-parts 方式)。デーモン連動の追加はスクリプトを 1 ファイル
// 置くだけ、削除はファイルを消すだけ。失敗は watcher 動作に影響させない
// (非同期・ログのみ)。有効 / 無効は実行ビットそのものなので、メニューからの
// 切り替えと chmod は同じ操作になる。
enum Hooks {
    /// 解像度を下げた後 / 元に戻した後
    static let events = ["on_low", "on_high"]

    static var hooksDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/awayview/hooks")

    static var log: (String) -> Void = { _ in }

    private static let lock = NSLock()
    private static var runs: [String: HookRun] = [:]

    static func directory(for event: String) -> URL {
        hooksDir.appendingPathComponent("\(event).d")
    }

    /// event のフックを名前順に。ディレクトリと隠しファイルは対象外
    /// (ディレクトリは実行ビットが立っているが実行できない)
    static func list(_ event: String) -> [HookScript] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory(for: event), includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return [] }
        return entries
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { HookScript(url: $0, isEnabled: fm.isExecutableFile(atPath: $0.path)) }
    }

    /// name は "on_low" / "on_high"
    static func run(_ name: String) {
        for script in list(name) where script.isEnabled {
            launch(script.url)
        }
    }

    /// メニューの「いま実行」。状態遷移を待たずに 1 つだけ試す
    static func runNow(_ script: HookScript) {
        guard script.isEnabled else { return }
        launch(script.url)
    }

    /// 実行ビットを付け外しする。付けるときは読める相手 (user / group / other) にだけ付ける
    static func setEnabled(_ url: URL, _ enabled: Bool) throws {
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: url.path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
        let executable = (mode & 0o444) >> 2
        let next = enabled ? (mode | executable | 0o100) : (mode & ~0o111)
        try fm.setAttributes([.posixPermissions: next], ofItemAtPath: url.path)
    }

    static func lastRun(of url: URL) -> HookRun? {
        lock.lock()
        defer { lock.unlock() }
        return runs[key(url)]
    }

    /// 同じファイルを別表記の URL (/var と /private/var など) で引いても当たるようにする
    private static func key(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    private static func record(_ url: URL, _ outcome: HookOutcome) {
        lock.lock()
        runs[key(url)] = HookRun(at: Date(), outcome: outcome)
        lock.unlock()
    }

    private static func launch(_ script: URL) {
        let event = script.deletingLastPathComponent().deletingPathExtension().lastPathComponent
        let label = "\(event)/\(script.lastPathComponent)"
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = script
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            // 終了を待たずに結果だけ拾う。フックが長く走っても watcher は止めない
            process.terminationHandler = { finished in
                let status = finished.terminationStatus
                record(script, .exited(status))
                if status != 0 { log("!! hook \(label) exited with status \(status)") }
            }
            do {
                try process.run()
            } catch {
                record(script, .launchFailed(error.localizedDescription))
                log("!! hook \(label) failed: \(error.localizedDescription)")
            }
        }
    }
}
