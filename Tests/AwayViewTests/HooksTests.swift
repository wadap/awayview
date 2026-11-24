import XCTest
@testable import AwayView

final class HooksTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssr-hooks-\(UUID().uuidString)")
        Hooks.hooksDir = dir
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func addScript(_ subdir: String, _ name: String, marker: URL, executable: Bool = true) throws {
        let d = dir.appendingPathComponent(subdir)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let script = d.appendingPathComponent(name)
        try "#!/bin/zsh\nprint -r -- \(name) >> '\(marker.path)'\n"
            .write(to: script, atomically: true, encoding: .utf8)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        }
    }

    private func waitForFile(_ url: URL, timeout: TimeInterval = 3,
                             until condition: (String) -> Bool = { _ in true }) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        var last: String?
        while Date() < deadline {
            if let s = try? String(contentsOf: url, encoding: .utf8) {
                last = s
                if condition(s) { return s }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return last
    }

    // on_low.d の実行可能スクリプトが全部呼ばれる
    func testRunsAllExecutableScriptsInDirectory() throws {
        let marker = dir.appendingPathComponent("marker")
        try addScript("on_low.d", "10-first", marker: marker)
        try addScript("on_low.d", "20-second", marker: marker)
        Hooks.run("on_low")
        let content = waitForFile(marker) { $0.contains("10-first") && $0.contains("20-second") }
        XCTAssertNotNil(content)
        XCTAssertTrue(content!.contains("10-first"))
        XCTAssertTrue(content!.contains("20-second"))
    }

    // 実行可能でないファイルはスキップされる
    func testSkipsNonExecutableFiles() throws {
        let marker = dir.appendingPathComponent("marker")
        try addScript("on_low.d", "runnable", marker: marker)
        try addScript("on_low.d", "not-runnable", marker: marker, executable: false)
        Hooks.run("on_low")
        let content = waitForFile(marker) { $0.contains("runnable") }
        XCTAssertNotNil(content)
        Thread.sleep(forTimeInterval: 0.3)   // not-runnable が誤実行されるなら追記される猶予
        let final = try String(contentsOf: marker, encoding: .utf8)
        XCTAssertTrue(final.contains("runnable"))
        XCTAssertFalse(final.contains("not-runnable"))
    }

    // on_high は on_high.d だけを見る
    func testUsesMatchingSubdirectory() throws {
        let lowMarker = dir.appendingPathComponent("low-marker")
        let highMarker = dir.appendingPathComponent("high-marker")
        try addScript("on_low.d", "low-hook", marker: lowMarker)
        try addScript("on_high.d", "high-hook", marker: highMarker)
        Hooks.run("on_high")
        XCTAssertNotNil(waitForFile(highMarker))
        XCTAssertNil(try? String(contentsOf: lowMarker, encoding: .utf8))
    }

    // ディレクトリが無くても何も起きない (クラッシュしない)
    func testMissingDirectoryIsFine() {
        Hooks.run("on_low")
        XCTAssertEqual(Hooks.list("on_low"), [])
    }

    // --- 一覧と有効 / 無効 (メニュー用) -----------------------------------------

    func testListIsSortedAndReportsEnabled() throws {
        let marker = dir.appendingPathComponent("marker")
        try addScript("on_low.d", "20-off", marker: marker, executable: false)
        try addScript("on_low.d", "10-on", marker: marker)
        let list = Hooks.list("on_low")
        XCTAssertEqual(list.map(\.name), ["10-on", "20-off"])
        XCTAssertEqual(list.map(\.isEnabled), [true, false])
    }

    // ディレクトリは実行ビットが立っているが、フックではない
    func testListSkipsDirectoriesAndHiddenFiles() throws {
        let marker = dir.appendingPathComponent("marker")
        try addScript("on_low.d", "real", marker: marker)
        try addScript("on_low.d", ".hidden", marker: marker)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("on_low.d/subdir"), withIntermediateDirectories: true)
        XCTAssertEqual(Hooks.list("on_low").map(\.name), ["real"])
    }

    func testSetEnabledTogglesExecutableBit() throws {
        let marker = dir.appendingPathComponent("marker")
        try addScript("on_low.d", "hook", marker: marker)
        let url = Hooks.list("on_low")[0].url

        try Hooks.setEnabled(url, false)
        XCTAssertEqual(Hooks.list("on_low").map(\.isEnabled), [false])
        Hooks.run("on_low")
        Thread.sleep(forTimeInterval: 0.3)   // 誤実行されるなら marker が出来る猶予
        XCTAssertNil(try? String(contentsOf: marker, encoding: .utf8), "無効にしたフックは走らない")

        try Hooks.setEnabled(url, true)
        XCTAssertEqual(Hooks.list("on_low").map(\.isEnabled), [true])
        Hooks.run("on_low")
        XCTAssertNotNil(waitForFile(marker))
    }

    // 有効化で読めない相手にまで実行権を配らない (600 → 700。755 にはしない)
    func testSetEnabledKeepsOtherPermissionBits() throws {
        let marker = dir.appendingPathComponent("marker")
        try addScript("on_low.d", "private", marker: marker, executable: false)
        let url = Hooks.list("on_low")[0].url
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try Hooks.setEnabled(url, true)
        XCTAssertEqual(mode(of: url), 0o700)
        try Hooks.setEnabled(url, false)
        XCTAssertEqual(mode(of: url), 0o600)
    }

    private func mode(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    // --- 実行結果 (メニュー用) -------------------------------------------------

    private func addRawScript(_ subdir: String, _ name: String, body: String) throws -> URL {
        let d = dir.appendingPathComponent(subdir)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let script = d.appendingPathComponent(name)
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    private func waitForRun(_ url: URL, timeout: TimeInterval = 3) -> HookRun? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let run = Hooks.lastRun(of: url) { return run }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    func testRecordsExitStatusAndLogsFailure() throws {
        var logged: [String] = []
        let lock = NSLock()
        Hooks.log = { message in lock.lock(); logged.append(message); lock.unlock() }
        defer { Hooks.log = { _ in } }

        let ok = try addRawScript("on_low.d", "ok", body: "#!/bin/zsh\nexit 0\n")
        let bad = try addRawScript("on_low.d", "bad", body: "#!/bin/zsh\nexit 3\n")
        XCTAssertNil(Hooks.lastRun(of: ok), "走らせる前は記録が無い")
        Hooks.run("on_low")

        XCTAssertEqual(waitForRun(ok)?.outcome, .exited(0))
        XCTAssertEqual(waitForRun(bad)?.outcome, .exited(3))
        lock.lock(); let lines = logged; lock.unlock()
        XCTAssertEqual(lines, ["!! hook on_low/bad exited with status 3"], "成功は黙り、失敗だけログに出す")
    }

    // シバン先が無いなど、起動そのものが失敗する場合
    func testRecordsLaunchFailure() throws {
        let broken = try addRawScript("on_high.d", "broken", body: "#!/nonexistent/interpreter\n")
        Hooks.run("on_high")
        guard case .launchFailed = waitForRun(broken)?.outcome else {
            return XCTFail("起動失敗として記録されるはず")
        }
    }

    func testRunNowRunsOnlyThatScript() throws {
        let marker = dir.appendingPathComponent("marker")
        try addScript("on_low.d", "10-target", marker: marker)
        try addScript("on_low.d", "20-other", marker: marker)
        Hooks.runNow(Hooks.list("on_low")[0])
        XCTAssertNotNil(waitForFile(marker) { $0.contains("10-target") })
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(try String(contentsOf: marker, encoding: .utf8).contains("20-other"))
    }
}
