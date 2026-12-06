import CShim
import XCTest

/// 合成した pcblist_n バッファで CShim の歩き方を検査する。
/// 実カーネルのバッファはブロック長がたまたま 8 の倍数に揃っていることがあり、
/// その OS では切り上げを落としても実接続のテストが通ってしまう
final class PCBListWalkTests: XCTestCase {
    private var buf: [UInt8] = []

    override func setUp() {
        super.setUp()
        buf = [UInt8](repeating: 0, count: 24)   // xinpgen
        put32(24, at: 0)                         // xig_len
    }

    private func put32(_ value: UInt32, at offset: Int) {
        withUnsafeBytes(of: value) { buf.replaceSubrange(offset..<offset + 4, with: $0) }
    }

    /// xi_len バイトのブロックを足し、XNU と同じく 8 バイト境界まで 0 で埋める。先頭オフセットを返す
    @discardableResult
    private func block(kind: UInt32, length: Int) -> Int {
        let start = buf.count
        buf += [UInt8](repeating: 0, count: (length + 7) & ~7)
        put32(UInt32(length), at: start)
        put32(kind, at: start + 4)
        return start
    }

    /// 接続 1 本ぶん: 長さが 8 の倍数でない無関係なブロック → INPCB → TCPCB
    private func connection(localPort: UInt16, foreign: [UInt8], state: UInt32 = 4) {
        block(kind: 0x01, length: 20)
        let inp = block(kind: 0x10, length: 104)
        buf[inp + 18] = UInt8(localPort >> 8)        // inp_lport (network byte order)
        buf[inp + 19] = UInt8(localPort & 0xFF)
        buf[inp + 44] = 0x1                          // inp_vflag = INP_IPV4
        buf.replaceSubrange(inp + 60..<inp + 64, with: foreign)   // inp46_foreign.ia46_addr4
        let tcp = block(kind: 0x20, length: 44)
        put32(state, at: tcp + 36)                   // t_state
    }

    private func walk(port: UInt16) -> [String] {
        var out = [CChar](repeating: 0, count: 1024)
        let n = buf.withUnsafeBufferPointer {
            $0.withMemoryRebound(to: CChar.self) { css_walk_pcblist($0.baseAddress, $0.count, port, &out, out.count) }
        }
        XCTAssertGreaterThanOrEqual(n, 0)
        return String(cString: out).split(separator: "\n").map(String.init)
    }

    func testWalksBlocksWhoseLengthIsNotMultipleOfEight() {
        connection(localPort: 5900, foreign: [100, 64, 0, 1])
        connection(localPort: 5900, foreign: [100, 64, 0, 2])
        XCTAssertEqual(walk(port: 5900), ["100.64.0.1", "100.64.0.2"])
    }

    func testFiltersByPortAndEstablishedState() {
        connection(localPort: 5900, foreign: [100, 64, 0, 1])
        connection(localPort: 22, foreign: [100, 64, 0, 2])
        connection(localPort: 5900, foreign: [100, 64, 0, 3], state: 3)   // SYN_RECEIVED
        XCTAssertEqual(walk(port: 5900), ["100.64.0.1"])
    }

    func testTruncatedBufferIsEmptyNotCrash() {
        buf = [UInt8](repeating: 0, count: 8)
        XCTAssertEqual(walk(port: 5900), [])
    }
}
