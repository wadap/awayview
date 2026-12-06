import XCTest
@testable import AwayView

final class AppDefaultsTests: XCTestCase {
    // .app の中では suite 名 = 自 bundle id になり、suite 指定の初期化が nil を返す。
    // テストプロセスでは起きないので、nil を返す入口を注入して再現する
    func testFallsBackToStandardWhenSuiteCannotBeOpened() {
        var asked: [String] = []
        let defaults = UserDefaults.awayView(open: { asked.append($0); return nil })
        XCTAssertTrue(defaults === UserDefaults.standard)
        XCTAssertEqual(asked, ["com.wadap.AwayView"])
    }

    func testUsesSuiteWhenItOpens() {
        let suite = UserDefaults(suiteName: "awayview-unit-tests-appdefaults")!
        XCTAssertTrue(UserDefaults.awayView(open: { _ in suite }) === suite)
    }
}
