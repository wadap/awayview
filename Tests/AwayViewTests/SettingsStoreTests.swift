import XCTest
@testable import AwayView

final class SettingsStoreTests: XCTestCase {
    let suite = "awayview-unit-tests"
    var defaults: UserDefaults!
    var now: Date!
    var store: SettingsStore!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        now = ISO8601DateFormatter().date(from: "2026-07-25T10:00:00+09:00")!
        store = SettingsStore(defaults: defaults, now: { self.now })
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // 未設定 = 既定値 (5900 + 7455 / Tailscale 範囲 / 自動)
    func testDefaults() {
        XCTAssertEqual(store.ports, [5900, 7455])
        XCTAssertEqual(store.cidrs, ["100.64.0.0/10", "fd7a:115c:a1e0::/48"])
        XCTAssertEqual(store.currentMode, .auto)
        XCTAssertFalse(store.overrideHigh)
        XCTAssertFalse(store.forceLow)
        XCTAssertNil(store.resLow)
        XCTAssertNil(store.resHigh)
        XCTAssertNil(store.modeChangedAt)
    }

    func testPortsRoundTripAndInvalidFallback() {
        store.ports = [5901, 7455]
        XCTAssertEqual(store.ports, [5901, 7455])
        defaults.set([0, 99999], forKey: "Ports")   // defaults 手書きで壊された値は既定へ
        XCTAssertEqual(store.ports, [5900, 7455])
        defaults.set([5900, 0, 5900, 22], forKey: "Ports")
        XCTAssertEqual(store.ports, [5900, 22], "範囲外を捨て、重複を除く")
    }

    // 旧キー Port からの引き継ぎ。1.0.x は設定を保存するたびに Port を書いていた
    func testLegacyPortMigration() {
        defaults.set(5900, forKey: "Port")
        XCTAssertEqual(store.ports, [5900, 7455], "既定のままなら新しい既定へ")
        defaults.set(5901, forKey: "Port")
        XCTAssertEqual(store.ports, [5901], "変えていた人の選択は広げない")
        defaults.set(99999, forKey: "Port")
        XCTAssertEqual(store.ports, [5900, 7455])
        defaults.set(5901, forKey: "Port")
        store.ports = [5900]
        XCTAssertEqual(store.ports, [5900], "保存後は Ports が優先。5900 だけ、も選べる")
    }

    func testParsePorts() {
        XCTAssertEqual(SettingsStore.parsePorts("5900, 7455"), [5900, 7455])
        XCTAssertEqual(SettingsStore.parsePorts(" 5900 7455,5900 "), [5900, 7455])
        XCTAssertEqual(SettingsStore.parsePorts("5900"), [5900])
        XCTAssertNil(SettingsStore.parsePorts(""))
        XCTAssertNil(SettingsStore.parsePorts("5900, abc"))
        XCTAssertNil(SettingsStore.parsePorts("5900, 70000"))
        XCTAssertNil(SettingsStore.parsePorts("0"))
    }

    func testCIDRRoundTrip() {
        store.cidrs = ["192.168.0.0/16"]
        XCTAssertEqual(store.cidrs, ["192.168.0.0/16"])
        store.cidrs = []
        XCTAssertEqual(store.cidrs, [])       // 空リスト = 自動切替オフ (既定に戻さない)
    }

    // モードは排他 + 切替時刻を記録 (メニューの「(HH:mm〜)」表示用)
    func testModeIsExclusiveAndStampsTime() {
        store.setMode(.high)
        XCTAssertTrue(store.overrideHigh)
        XCTAssertFalse(store.forceLow)
        XCTAssertEqual(store.modeChangedAt, now)
        store.setMode(.low)
        XCTAssertFalse(store.overrideHigh)
        XCTAssertTrue(store.forceLow)
        store.setMode(.auto)
        XCTAssertEqual(store.currentMode, .auto)
        XCTAssertFalse(store.overrideHigh)
        XCTAssertFalse(store.forceLow)
    }

    // 手動モードの基準 (選んだときの接続の有無) は保存され、選び直しと解除で消える
    func testManualAnchorIsStoredAndClearedByModeChanges() {
        XCTAssertNil(store.manualAnchor)
        store.setMode(.low)
        store.manualAnchor = true
        XCTAssertEqual(SettingsStore(defaults: defaults).manualAnchor, true, "再起動をまたいで残る")
        store.setMode(.high)
        XCTAssertNil(store.manualAnchor, "選び直したら観測し直す")
        store.manualAnchor = false
        XCTAssertEqual(store.manualAnchor, false, "「接続なし」は未観測 (nil) と区別する")
        store.releaseManualMode()
        XCTAssertEqual(store.currentMode, .auto)
        XCTAssertNil(store.manualAnchor)
        XCTAssertEqual(store.modeChangedAt, now)
    }

    func testResSelectionRoundTrip() {
        store.setResLow("1920x810")
        store.setResHigh("2560x1080")
        XCTAssertEqual(store.resLow, "1920x810")
        XCTAssertEqual(store.resHigh, "2560x1080")
        store.setResLow(nil)
        store.setResHigh(nil)
        XCTAssertNil(store.resLow)
        XCTAssertNil(store.resHigh)
    }

    // 未設定なら自動チェックは有効。明示的に false を書いたときだけ無効
    func testAutoCheckDefaultsToEnabled() {
        XCTAssertTrue(store.autoCheckEnabled)
        store.autoCheckEnabled = false
        XCTAssertFalse(store.autoCheckEnabled)
        store.autoCheckEnabled = true
        XCTAssertTrue(store.autoCheckEnabled)
    }

    func testLastCheckedAtRoundTrip() {
        XCTAssertNil(store.lastCheckedAt)
        store.lastCheckedAt = now
        XCTAssertEqual(store.lastCheckedAt, now)
        store.lastCheckedAt = nil
        XCTAssertNil(store.lastCheckedAt)
    }
}
