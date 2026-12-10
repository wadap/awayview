import Foundation

enum WatchMode {
    case auto, high, low
}

extension UserDefaults {
    static let awayViewSuite = "com.wadap.AwayView"

    /// アプリの設定ドメイン。.app として動くとき suite 名は自 bundle id と同じになり、
    /// その場合 suite 指定の初期化は nil を返す。同じドメインを指すのは .standard
    static func awayView(open: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }) -> UserDefaults {
        open(awayViewSuite) ?? .standard
    }
}

// UserDefaults ベースの設定と手動モード。旧ファイルフラグ
// (override / force_low / res_high / res_low) の後継。StateMachine へは
// ModeFlags として渡す。キー: Ports (旧 Port) / CIDRs / Mode / ModeChangedAt / ModeAnchor /
// ResLow / ResHigh / AutoCheckUpdates / LastCheckedAt
final class SettingsStore: ModeFlags {
    /// 5900 = macOS 画面共有、7455 = Sill の Remote Access (iPhone / iPad から VPN 越し)
    static let defaultPorts: [UInt16] = [5900, 7455]
    private static let legacyDefaultPort = 5900

    private let defaults: UserDefaults
    private let now: () -> Date

    init(defaults: UserDefaults, now: @escaping () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
    }

    /// アプリ本体用
    convenience init() {
        self.init(defaults: .awayView())
    }

    // --- 監視設定 -----------------------------------------------------

    /// 監視するローカルポート (重複なし・保存順)。どれか 1 つへの接続で「リモート接続中」。
    /// 未保存のときは旧キー Port を読む: 既定の 5900 のまま (または未設定) なら現在の既定へ、
    /// 変更されていればその 1 つだけを引き継ぐ
    var ports: [UInt16] {
        get {
            if let saved = defaults.array(forKey: "Ports") {
                let valid = Self.normalize(saved.compactMap { $0 as? Int })
                return valid.isEmpty ? Self.defaultPorts : valid
            }
            let legacy = defaults.integer(forKey: "Port")
            if legacy != Self.legacyDefaultPort, (1...65535).contains(legacy) { return [UInt16(legacy)] }
            return Self.defaultPorts
        }
        set { defaults.set(Self.normalize(newValue.map(Int.init)).map(Int.init), forKey: "Ports") }
    }

    /// 範囲外を捨て、順序を保って重複を除く (defaults 手書きで壊された値への備え)
    private static func normalize(_ values: [Int]) -> [UInt16] {
        var seen = Set<UInt16>()
        return values.compactMap { v in
            guard (1...65535).contains(v) else { return nil }
            let port = UInt16(v)
            return seen.insert(port).inserted ? port : nil
        }
    }

    /// 設定欄の文字列 ("5900, 7455") を解釈する。1 つでも不正なら nil
    static func parsePorts(_ text: String) -> [UInt16]? {
        let tokens = text.split(whereSeparator: { $0 == "," || $0.isWhitespace })
        guard !tokens.isEmpty else { return nil }
        var values: [Int] = []
        for token in tokens {
            guard let v = Int(token), (1...65535).contains(v) else { return nil }
            values.append(v)
        }
        return normalize(values)
    }

    var cidrs: [String] {
        get { defaults.stringArray(forKey: "CIDRs") ?? CIDRMatcher.defaultCIDRs }
        set { defaults.set(newValue, forKey: "CIDRs") }
    }

    // --- 手動モード -----------------------------------------------------

    var currentMode: WatchMode {
        switch defaults.string(forKey: "Mode") {
        case "high": return .high
        case "low": return .low
        default: return .auto
        }
    }

    func setMode(_ mode: WatchMode) {
        switch mode {
        case .auto: defaults.removeObject(forKey: "Mode")
        case .high: defaults.set("high", forKey: "Mode")
        case .low: defaults.set("low", forKey: "Mode")
        }
        defaults.set(now(), forKey: "ModeChangedAt")
        defaults.removeObject(forKey: "ModeAnchor")   // 選び直したら接続の有無を観測し直す
    }

    var modeChangedAt: Date? { defaults.object(forKey: "ModeChangedAt") as? Date }

    // --- ModeFlags ------------------------------------------------------

    /// 再起動をまたいで残す。リモート中に低解像度へ固定したまま再起動しても、
    /// 起動後に接続が無ければ自動判定へ戻れるようにするため
    var manualAnchor: Bool? {
        get { defaults.object(forKey: "ModeAnchor") as? Bool }
        set { setOrRemove("ModeAnchor", newValue) }
    }

    func releaseManualMode() { setMode(.auto) }

    var overrideHigh: Bool { currentMode == .high }
    var forceLow: Bool { currentMode == .low }
    var resLow: String? { defaults.string(forKey: "ResLow") }
    var resHigh: String? { defaults.string(forKey: "ResHigh") }

    func setResLow(_ res: String?) { setOrRemove("ResLow", res) }
    func setResHigh(_ res: String?) { setOrRemove("ResHigh", res) }

    // --- 更新 -----------------------------------------------------------

    /// 既定は有効。UserDefaults に未登録のとき integer/bool の既定 false と区別するため
    /// object 経由で読む
    var autoCheckEnabled: Bool {
        get { defaults.object(forKey: "AutoCheckUpdates") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "AutoCheckUpdates") }
    }

    /// 最終チェック時刻。再起動を繰り返しても過剰にチェックしないための記録
    var lastCheckedAt: Date? {
        get { defaults.object(forKey: "LastCheckedAt") as? Date }
        set {
            if let newValue { defaults.set(newValue, forKey: "LastCheckedAt") }
            else { defaults.removeObject(forKey: "LastCheckedAt") }
        }
    }

    private func setOrRemove<Value>(_ key: String, _ value: Value?) {
        if let value { defaults.set(value, forKey: key) }
        else { defaults.removeObject(forKey: key) }
    }
}
