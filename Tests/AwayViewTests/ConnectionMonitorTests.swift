import XCTest
@testable import AwayView

final class ConnectionMonitorSmokeTests: XCTestCase {
    // 実カーネルバッファを歩いてクラッシュしないこと (中身は環境依存なので緩い検証)
    func testWalksRealBufferWithoutCrash() {
        _ = ConnectionMonitor(localPorts: [5900, 7455]).establishedForeignIPs()
        _ = ConnectionMonitor(localPorts: [22]).establishedForeignIPs()
    }

    // localPort フィルタ: 存在しないはずのポートでは空になる
    func testFiltersByLocalPort() {
        XCTAssertEqual(ConnectionMonitor(localPorts: [1]).establishedForeignIPs(), [])
    }

    // ループバックに本物の接続を 1 本張り、カーネルのバッファからそれを見つけること。
    // CShim の構造体レイアウトやブロックの歩き方 (8 バイト境界への切り上げ) が
    // 崩れると、エラーにならず「接続 0 件」を返す。それを検出できるのはこのテストだけ
    func testFindsRealEstablishedConnection() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")   // sin_port = 0: 空きポートを割り当てさせる
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        func withSockaddr<T>(_ body: (UnsafeMutablePointer<sockaddr>) -> T) -> T {
            withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
            }
        }
        XCTAssertEqual(withSockaddr { Darwin.bind(listener, $0, length) }, 0, "bind: errno \(errno)")
        XCTAssertEqual(listen(listener, 1), 0)
        XCTAssertEqual(withSockaddr { getsockname(listener, $0, &length) }, 0)
        let port = UInt16(bigEndian: addr.sin_port)

        let client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(client) }
        XCTAssertEqual(withSockaddr { connect(client, $0, length) }, 0, "connect: errno \(errno)")
        let accepted = accept(listener, nil, nil)
        XCTAssertGreaterThanOrEqual(accepted, 0)
        defer { close(accepted) }

        XCTAssertEqual(ConnectionMonitor(localPorts: [port]).enumerateForeignIPs(), ["127.0.0.1"])
    }
}

// 列挙結果の三値化。ここが潰れると一過性の sysctl 失敗が「切断」に化ける
final class ConnectionProbeTests: XCTestCase {
    private let cidrs = CIDRMatcher(["100.64.0.0/10"])

    /// lister をすげ替えたモニタ。code < 0 はエラー、>= 0 は ips を書き込んだ件数
    private func monitor(code: Int32, ips: [String] = []) -> ConnectionMonitor {
        ConnectionMonitor(localPorts: [5900], matcher: cidrs) { _, out, cap in
            let text = ips.joined(separator: "\n")
            if !text.isEmpty {
                let bytes = Array(text.utf8CString)
                precondition(bytes.count <= cap)
                for (i, b) in bytes.enumerated() { out[i] = b }
            }
            return code
        }
    }

    func testEnumerationErrorIsUnavailable() {
        XCTAssertEqual(monitor(code: -1).probe(), .unavailable,
                       "列挙エラーは「接続なし」ではなく判定不能")
    }

    func testZeroConnectionsIsNone() {
        XCTAssertEqual(monitor(code: 0).probe(), ConnectionProbe.none)
    }

    func testMatchingConnectionIsRemote() {
        XCTAssertEqual(monitor(code: 1, ips: ["100.79.107.126"]).probe(),
                       .remote(RemotePeer(ip: "100.79.107.126", port: 5900)))
    }

    func testConnectionOutsideCIDRIsNone() {
        XCTAssertEqual(monitor(code: 1, ips: ["192.168.1.5"]).probe(), ConnectionProbe.none)
    }

    func testEnumerationErrorIsDistinctFromEmptyList() {
        XCTAssertNil(monitor(code: -1).enumerateForeignIPs())
        XCTAssertEqual(monitor(code: 0).enumerateForeignIPs(), [])
    }
}

// 複数ポートの監視。画面共有 (5900) 以外の経路 (Sill の 7455 など) でも下げるため
final class MultiPortProbeTests: XCTestCase {
    private let cidrs = CIDRMatcher(["100.64.0.0/10"])

    /// ポートごとに結果を返すモニタ。表に無いポートは 0 件、failing は列挙エラー
    private func monitor(_ table: [UInt16: [String]], ports: [UInt16],
                         failing: Set<UInt16> = []) -> ConnectionMonitor {
        ConnectionMonitor(localPorts: ports, matcher: cidrs) { port, out, cap in
            if failing.contains(port) { return -1 }
            let ips = table[port] ?? []
            guard !ips.isEmpty else { return 0 }
            let bytes = Array(ips.joined(separator: "\n").utf8CString)
            precondition(bytes.count <= cap)
            for (i, b) in bytes.enumerated() { out[i] = b }
            return Int32(ips.count)
        }
    }

    func testConnectionOnSecondPortIsRemote() {
        XCTAssertEqual(monitor([7455: ["100.79.107.126"]], ports: [5900, 7455]).probe(),
                       .remote(RemotePeer(ip: "100.79.107.126", port: 7455)), "どのポートへの接続かも返す")
    }

    func testUnwatchedPortIsIgnored() {
        XCTAssertEqual(monitor([7455: ["100.79.107.126"]], ports: [5900]).probe(),
                       ConnectionProbe.none)
    }

    func testCollectsForeignIPsAcrossPorts() {
        let m = monitor([5900: ["192.168.1.5"], 7455: ["100.79.107.126"]], ports: [5900, 7455])
        XCTAssertEqual(m.enumerateForeignIPs(), ["192.168.1.5", "100.79.107.126"])
        XCTAssertEqual(m.probe(), .remote(RemotePeer(ip: "100.79.107.126", port: 7455)), "CIDR 外の接続に隠されない")
    }

    func testFailureOnAnyPortIsUnavailable() {
        // 5900 は 0 件で読めたが 7455 が読めない → 「接続なし」と言い切れない
        XCTAssertEqual(monitor([:], ports: [5900, 7455], failing: [7455]).probe(), .unavailable)
    }

    func testNoPortsIsNone() {
        XCTAssertEqual(monitor([5900: ["100.79.107.126"]], ports: []).probe(), ConnectionProbe.none)
    }
}
