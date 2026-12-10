import CShim
import Foundation

// 監視ポート (複数可) への ESTABLISHED 接続を sysctl (CShim 経由) から列挙する。
// netstat と同じ情報源なので root 不要で全プロセスのソケットが見える。

/// CShim の列挙呼び出し。戻り値は件数、負値はエラー
typealias ForeignIPLister = (UInt16, UnsafeMutablePointer<CChar>, Int) -> Int32

struct ConnectionMonitor: ConnectionObserving {
    let localPorts: [UInt16]
    let matcher: CIDRMatcher
    let lister: ForeignIPLister

    init(localPorts: [UInt16] = SettingsStore.defaultPorts,
         matcher: CIDRMatcher = CIDRMatcher(CIDRMatcher.defaultCIDRs),
         lister: @escaping ForeignIPLister = css_list_established_foreign) {
        self.localPorts = localPorts
        self.matcher = matcher
        self.lister = lister
    }

    func probe() -> ConnectionProbe {
        guard let peers = enumeratePeers() else { return .unavailable }
        if let peer = peers.first(where: { matcher.matches($0.ip) }) { return .remote(peer) }
        return ConnectionProbe.none
    }

    /// local port が監視ポートのどれかに一致する ESTABLISHED 接続の相手一覧。
    /// 1 ポートでも列挙に失敗したら nil (「接続 0 件」と区別するため空配列にしない。
    /// 一部だけ読めた結果で「接続なし」と判定すると、切断と誤認して解像度を戻してしまう)
    func enumeratePeers() -> [RemotePeer]? {
        var all: [RemotePeer] = []
        for port in localPorts {
            guard let ips = enumerateForeignIPs(on: port) else { return nil }
            all += ips.map { RemotePeer(ip: $0, port: port) }
        }
        return all
    }

    func enumerateForeignIPs() -> [String]? { enumeratePeers()?.map(\.ip) }

    private func enumerateForeignIPs(on port: UInt16) -> [String]? {
        var out = [CChar](repeating: 0, count: 16 * 1024)
        let n = lister(port, &out, out.count)
        guard n >= 0 else { return nil }   // 負値は列挙エラー: 「0 件」に潰さない
        guard n > 0 else { return [] }
        return String(cString: out).split(separator: "\n").map(String.init)
    }

    /// 列挙失敗を空扱いにする簡易版 (CLI 表示用)
    func establishedForeignIPs() -> [String] { enumerateForeignIPs() ?? [] }
}

/// 毎 tick 現在の設定でモニタを組む (ポート・CIDR 変更を再起動なしで反映)
struct SettingsBackedConnection: ConnectionObserving {
    let settings: SettingsStore

    func probe() -> ConnectionProbe {
        ConnectionMonitor(localPorts: settings.ports,
                          matcher: CIDRMatcher(settings.cidrs)).probe()
    }
}
