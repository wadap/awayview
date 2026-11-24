import AppKit
import Carbon.HIToolbox

// メニューバー UI とアプリ全体の組み立て。メニュー構成は SwiftBar 版と同一
// (3 モードラジオ + 解像度サブメニュー + ログ + 常駐設定 + 終了)。
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let writer: ObservationWriter
    private let settings: SettingsStore
    private let display: RealDisplayController
    private var machine: StateMachine!
    private var statusItem: NSStatusItem!
    private var timer: DispatchSourceTimer?
    private var gate = SleepGate()
    private var paused = false        // スリープ通知で止めている (ログを対にするため)
    private var sleepObservers: [NSObjectProtocol] = []
    private var settingsWindow: SettingsWindowController?
    private var relinkHotKey: HotKey?

    private var currentState: WatchState = .home
    private var currentIP: String?
    private var lastLogged: WatchState?
    private let origin = InstallOrigin.detect()
    private let version = AppVersion.current()
    private var pendingRelease: Release?
    private var isChecking = false
    private var isInstalling = false
    private var updateTimer: DispatchSourceTimer?

    init(stateDirectory: URL? = nil) {
        self.writer = stateDirectory.map { ObservationWriter(directory: $0) } ?? ObservationWriter()
        self.settings = SettingsStore()
        self.display = RealDisplayController()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        display.log = { [writer] message in writer.log(message) }
        Hooks.log = { [writer] message in writer.log(message) }

        machine = StateMachine(
            connection: SettingsBackedConnection(settings: settings),
            display: display,
            flags: settings
        ) { [weak self] state, ip in
            self?.stateChanged(state, ip)
        }
        machine.onLowApplied = { Hooks.run("on_low") }
        machine.onHighRestored = { Hooks.run("on_high") }
        // 列挙不能は状態遷移ではないので writeState はせず、ログにだけ残す。
        // 連続すると sysctl 側の恒常的な問題を示す
        machine.onProbeUnavailable = { [writer] in
            writer.log("!! connection probe unavailable (holding previous state)")
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🏠"
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        writer.log("watcher started (native)")
        observeSleep()

        // 黒画面のときに目で見ずに押せるよう、当て直しはホットキーでも出す (⌃⌥⌘R)
        relinkHotKey = HotKey(keyCode: kVK_ANSI_R, modifiers: controlKey | optionKey | cmdKey) { [weak self] in
            self?.relink(source: "hotkey")
        }
        if relinkHotKey == nil {
            writer.log("!! relink hotkey registration failed")
        }

        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 3)   // POLL_INTERVAL 相当
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t

        // 更新チェック: 起動 5 分後から 1 時間ごとに「24 時間経ったか」を見る。
        // 判定を時刻ベースにしているのは、再起動を繰り返しても過剰に叩かないため
        let u = DispatchSource.makeTimerSource(queue: .main)
        u.schedule(deadline: .now() + 300, repeating: 3600)
        u.setEventHandler { [weak self] in self?.autoCheckIfDue() }
        u.resume()
        updateTimer = u

        // install() は背景キューから呼ぶので、writer への書き込みも main に寄せて
        // tick 側のログと競合 (同じオフセットへの書き込み) しないようにする
        UpdateInstaller.log = { [writer] message in
            DispatchQueue.main.async { writer.log(message) }
        }
    }

    private func tick() {
        // スリープ中と復帰直後の猶予は何もしない (アイコン更新も CG を叩くので止める)。
        // タイマーは回したままにする: suspend/resume は回数が釣り合わないと crash するが、
        // スリープ通知は対で届く保証が無い
        guard gate.isOpen(now: uptime()) else { return }
        if paused {
            paused = false
            writer.log("-- resumed")
            machine.resetBackoff()   // 復帰直後は通る見込みが高いので待たせない
        }
        machine.tick()
        updateIcon()
    }

    // --- スリープ / 復帰 ---------------------------------------------------

    private func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// システムスリープとディスプレイスリープの両方を見る。クラムシェル運用では
    /// システムは起きたままディスプレイだけ消えている時間が長く、その間の
    /// 表示適用は約 10 秒ブロックして必ず失敗する (実機で発生済み)
    private func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        func observe(_ name: Notification.Name, _ handler: @escaping (AppController) -> Void) {
            sleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                handler(self)
            })
        }
        observe(NSWorkspace.willSleepNotification) {
            $0.gate.systemWillSleep()
            $0.notePaused("system sleep")
        }
        observe(NSWorkspace.screensDidSleepNotification) {
            $0.gate.screensDidSleep()
            $0.notePaused("display sleep")
        }
        observe(NSWorkspace.didWakeNotification) { $0.gate.systemDidWake(now: $0.uptime()) }
        observe(NSWorkspace.screensDidWakeNotification) { $0.gate.screensDidWake(now: $0.uptime()) }
    }

    private func notePaused(_ reason: String) {
        guard !paused else { return }
        paused = true
        writer.log("-- paused (\(reason))")
    }

    private func stateChanged(_ state: WatchState, _ ip: String?) {
        currentState = state
        currentIP = ip
        if state != lastLogged {
            switch state {
            case .low: writer.log("-> LOW (remote connection)")
            case .lowManual: writer.log("-> LOW (manual)")
            case .override: writer.log("-> HIGH (override)")
            case .home: writer.log("-> HIGH (restored)")
            }
            lastLogged = state
        }
        writer.writeState(state, remoteIP: ip)
    }

    private func updateIcon() {
        let icon: String
        if display.resolveTarget() == nil {
            icon = "⚠️"
        } else {
            switch currentState {
            case .low, .lowManual: icon = "💻"
            case .override: icon = "📌"
            case .home: icon = "🏠"
            }
        }
        statusItem.button?.title = icon
    }

    // --- 更新 ------------------------------------------------------------

    private func autoCheckIfDue() {
        guard settings.autoCheckEnabled else { return }
        if let last = settings.lastCheckedAt, Date().timeIntervalSince(last) < 24 * 3600 {
            return
        }
        checkForUpdates(manual: false)
    }

    private func checkForUpdates(manual: Bool) {
        guard !isChecking, let version else { return }
        isChecking = true
        let checker = UpdateChecker(fetcher: GitHubReleaseFetcher(), currentVersion: version)
        // ネットワーク I/O は同期なので背景キューで回す
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = checker.check()
            DispatchQueue.main.async { self?.checkFinished(result, manual: manual) }
        }
    }

    private func checkFinished(_ result: UpdateCheckResult, manual: Bool) {
        isChecking = false
        switch result {
        case .upToDate:
            // 確認が成立したときだけ次回起点を進める。失敗を「確認済み」と
            // 混同すると v1.0.0 の sysctl 誤判定と同じ形の穴になる
            settings.lastCheckedAt = Date()
            pendingRelease = nil
            writer.log("update check: up to date")
            if manual, let version {
                alert(L("update.up_to_date", version.description))
            }
        case .available(let release):
            settings.lastCheckedAt = Date()
            pendingRelease = release
            writer.log("update check: \(release.version) available")
            // 手動確認で「見つかった」だけ無反応だと、ユーザーが唯一知りたい
            // 結果が黙ることになる。メニュー項目の変化は開き直さないと見えない
            if manual { alert(L("update.available", release.version.description)) }
        case .failed(let reason):
            // 確認できなかっただけ。watcher は止めない (hooks の失敗と同じ規律)。
            // lastCheckedAt は進めない — 次の 1 時間 tick でまた試す
            writer.log("!! update check failed: \(reason)")
            if manual { alert(L("update.failed", reason)) }
        }
    }

    @objc private func checkForUpdatesManually() {
        checkForUpdates(manual: true)
    }

    @objc private func copyBrewCommand() {
        let command = "brew upgrade --cask awayview"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        alert(L("update.copied", command))
    }

    @objc private func installUpdate() {
        guard let release = pendingRelease else { return }
        // 低解像度のまま再起動すると、その解像度をホームとして誤学習しうる。
        // .override はホーム解像度を維持したまま毎 tick 追従する状態なので許可し、
        // 実際に下がっている .low / .lowManual だけを塞ぐ (将来状態が増えたときに
        // 見落とさないよう「許可する側」ではなく「塞ぐ側」を明示する)
        switch currentState {
        case .low, .lowManual:
            alert(L("update.blocked_low"))
            return
        case .home, .override:
            break
        }
        guard !isInstalling else { return }
        isInstalling = true
        writer.log("update: installing \(release.version)")
        // install はネットワーク取得 + ditto + 署名検証を含み同期でブロックする。
        // main で回すと 3 秒 tick の watcher も一緒に止まってしまうので背景キューへ
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = UpdateInstaller.install(release)
            DispatchQueue.main.async { self?.installFinished(outcome, release: release) }
        }
    }

    private func installFinished(_ outcome: InstallOutcome, release: Release) {
        isInstalling = false
        switch outcome {
        case .ok:
            // ダウンロード中に接続が来て解像度が下がっている可能性がある。
            // クリック時点のガードだけでは足りないので、再起動の直前にもう一度見る
            switch currentState {
            case .home, .override:
                UpdateInstaller.relaunch()
                NSApp.terminate(nil)
            case .low, .lowManual:
                writer.log("update: installed but not restarted (display lowered)")
                alert(L("update.installed_no_restart"))
            }
        case .failed(let reason):
            writer.log("!! update failed: \(reason)")
            alertWithReleasesLink(L("update.install_failed", reason), url: release.htmlURL)
        }
    }

    // runModal は nested run loop を回す。これを DispatchQueue.main.async の
    // ブロックの中から入ると main キューが drain されず、同じキューに載っている
    // 3 秒 tick が止まる (実測: 1 秒のモーダル表示中に 0 tick)。update.installed_no_restart
    // は「DL 中に低解像度へ落ちた」ことが表示理由なので、そこで watcher が凍ると
    // 切断しても解像度が戻らない。run loop 自身から入り直せば背後で tick が回り続ける
    private func runModalOffMainQueueBlock(_ body: @escaping () -> Void) {
        RunLoop.main.perform(inModes: [.common], block: body)
    }

    private func alert(_ message: String) {
        runModalOffMainQueueBlock {
            NSApp.activate(ignoringOtherApps: true)   // accessory アプリなので明示活性化
            let a = NSAlert()
            a.messageText = message
            a.addButton(withTitle: L("update.ok"))
            a.runModal()
        }
    }

    private func alertWithReleasesLink(_ message: String, url: URL) {
        runModalOffMainQueueBlock {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = message
            a.addButton(withTitle: L("update.open_releases"))
            a.addButton(withTitle: L("update.ok"))
            if a.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func updateMenuItem() -> NSMenuItem {
        if isInstalling {
            return disabled(L("menu.installing"))
        }
        if isChecking {
            return disabled(L("menu.checking"))
        }
        guard let release = pendingRelease else {
            let item = NSMenuItem(title: L("menu.check_updates"),
                                  action: #selector(checkForUpdatesManually),
                                  keyEquivalent: "")
            item.target = self
            return item
        }
        switch origin {
        case .homebrew:
            // brew 管理下でアプリが自分を置き換えると brew 側の版情報がずれる。
            // ここではコマンドを渡すだけにする
            let item = NSMenuItem(title: L("menu.update_available_brew", release.version.description),
                                  action: #selector(copyBrewCommand),
                                  keyEquivalent: "")
            item.target = self
            return item
        case .direct:
            let item = NSMenuItem(title: L("menu.update_available", release.version.description),
                                  action: #selector(installUpdate),
                                  keyEquivalent: "")
            item.target = self
            return item
        }
    }

    // --- メニュー構築 (開くたびに再構築) ----------------------------------

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if display.resolveTarget() == nil {
            menu.addItem(disabled(L("menu.no_display")))
            menu.addItem(.separator())
        }

        menu.addItem(disabled(L("menu.state", stateLabel())))
        menu.addItem(disabled(L("menu.connection", currentIP ?? L("menu.connection.none"))))
        menu.addItem(.separator())

        let mode = settings.currentMode
        menu.addItem(modeItem(L("mode.auto"), .auto, current: mode))
        menu.addItem(modeItem(L("mode.high"), .high, current: mode))
        menu.addItem(modeItem(L("mode.low"), .low, current: mode))
        menu.addItem(.separator())

        let modes = display.resolveTarget().map { DisplayController.allModes(for: $0) } ?? []
        menu.addItem(resParent(kind: .high, modes: modes))
        menu.addItem(resParent(kind: .low, modes: modes))
        menu.addItem(.separator())

        let relinkItem = NSMenuItem(title: L("menu.relink"), action: #selector(relinkFromMenu), keyEquivalent: "r")
        relinkItem.keyEquivalentModifierMask = [.control, .option, .command]
        relinkItem.target = self
        menu.addItem(relinkItem)
        menu.addItem(.separator())

        menu.addItem(hooksParent())

        let logItem = NSMenuItem(title: L("menu.open_log"), action: #selector(openLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        let settingsItem = NSMenuItem(title: L("menu.settings"), action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())
        menu.addItem(disabled(L("menu.version", version?.description ?? "dev")))
        menu.addItem(updateMenuItem())
        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func stateLabel() -> String {
        switch currentState {
        case .home: return L("state.home")
        case .low: return L("state.low")
        case .lowManual: return L("state.low_manual", modeTimeSuffix())
        case .override: return L("state.override", modeTimeSuffix())
        }
    }

    private func modeTimeSuffix() -> String {
        guard let date = settings.modeChangedAt else { return "" }
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return L("state.time_suffix", f.string(from: date))
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func modeItem(_ title: String, _ mode: WatchMode, current: WatchMode) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(selectMode(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = mode
        item.state = mode == current ? .on : .off
        return item
    }

    private enum ResKind { case high, low }

    private func resParent(kind: ResKind, modes: [DisplayModeInfo]) -> NSMenuItem {
        let selected = kind == .high ? settings.resHigh : settings.resLow
        let defaultLabel: String
        switch kind {
        case .high:
            let home = display.storedHome().map { " (\($0.width)x\($0.height))" } ?? ""
            defaultLabel = L("res.high.default", home)
        case .low:
            defaultLabel = L("res.low.default")
        }
        let title = kind == .high ? L("res.high.title", selected ?? defaultLabel)
                                  : L("res.low.title", selected ?? defaultLabel)
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()

        let def = NSMenuItem(title: defaultLabel,
                             action: kind == .high ? #selector(selectResHigh(_:)) : #selector(selectResLow(_:)),
                             keyEquivalent: "")
        def.target = self
        def.representedObject = nil as String?
        def.state = selected == nil ? .on : .off
        submenu.addItem(def)

        var seen = Set<String>()
        for m in modes.sorted(by: { ($0.width, $0.height) > ($1.width, $1.height) }) {
            guard seen.insert(m.resString).inserted else { continue }
            let item = NSMenuItem(title: m.resString,
                                  action: kind == .high ? #selector(selectResHigh(_:)) : #selector(selectResLow(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = m.resString
            item.state = selected == m.resString ? .on : .off
            submenu.addItem(item)
        }
        parent.submenu = submenu
        return parent
    }

    // --- フック ----------------------------------------------------------

    /// フックの一覧・有効 / 無効・直近の結果をまとめたサブメニュー。
    /// 有効 = 実行ビットなので、ここでの切り替えは chmod と同じ
    private func hooksParent() -> NSMenuItem {
        let parent = NSMenuItem(title: L("menu.hooks"), action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for event in Hooks.events {
            submenu.addItem(disabled(L("hooks.\(event)")))
            let scripts = Hooks.list(event)
            if scripts.isEmpty {
                let none = disabled(L("hooks.none"))
                none.indentationLevel = 1
                submenu.addItem(none)
            }
            for script in scripts {
                submenu.addItem(hookItem(script))
            }
            submenu.addItem(.separator())
        }
        let open = NSMenuItem(title: L("hooks.open_folder"), action: #selector(openHooksFolder), keyEquivalent: "")
        open.target = self
        submenu.addItem(open)
        parent.submenu = submenu
        return parent
    }

    private func hookItem(_ script: HookScript) -> NSMenuItem {
        let last = Hooks.lastRun(of: script.url)
        let failed = last.map { !$0.outcome.isSuccess } ?? false
        let item = NSMenuItem(title: failed ? "\(script.name) ⚠️" : script.name, action: nil, keyEquivalent: "")
        item.indentationLevel = 1
        item.state = script.isEnabled ? .on : .off

        let submenu = NSMenu()
        submenu.addItem(disabled(hookStatusLabel(last)))
        submenu.addItem(.separator())

        let toggle = NSMenuItem(title: L("hooks.enabled"), action: #selector(toggleHook(_:)), keyEquivalent: "")
        toggle.target = self
        toggle.representedObject = script
        toggle.state = script.isEnabled ? .on : .off
        submenu.addItem(toggle)

        let run = NSMenuItem(title: L("hooks.run_now"),
                             action: script.isEnabled ? #selector(runHookNow(_:)) : nil, keyEquivalent: "")
        run.target = self
        run.representedObject = script
        run.isEnabled = script.isEnabled
        submenu.addItem(run)

        let reveal = NSMenuItem(title: L("hooks.reveal"), action: #selector(revealHook(_:)), keyEquivalent: "")
        reveal.target = self
        reveal.representedObject = script
        submenu.addItem(reveal)

        item.submenu = submenu
        return item
    }

    private func hookStatusLabel(_ last: HookRun?) -> String {
        guard let last else { return L("hooks.last.never") }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        let at = f.string(from: last.at)
        switch last.outcome {
        case .exited(0): return L("hooks.last.ok", at)
        case .exited(let status): return L("hooks.last.exit", at, Int(status))
        case .launchFailed(let reason): return L("hooks.last.launch_failed", at, reason)
        }
    }

    @objc private func toggleHook(_ sender: NSMenuItem) {
        guard let script = sender.representedObject as? HookScript else { return }
        do {
            try Hooks.setEnabled(script.url, !script.isEnabled)
        } catch {
            alert(L("hooks.toggle_failed", script.name, error.localizedDescription))
        }
    }

    @objc private func runHookNow(_ sender: NSMenuItem) {
        guard let script = sender.representedObject as? HookScript else { return }
        Hooks.runNow(script)
    }

    // 開くのではなく Finder で選択する。拡張子の無い実行ファイルを開くと
    // ターミナルで実行されてしまう
    @objc private func revealHook(_ sender: NSMenuItem) {
        guard let script = sender.representedObject as? HookScript else { return }
        NSWorkspace.shared.activateFileViewerSelecting([script.url])
    }

    @objc private func openHooksFolder() {
        // 初回でも置き場所が分かるよう、無ければ作ってから開く
        for event in Hooks.events {
            try? FileManager.default.createDirectory(at: Hooks.directory(for: event),
                                                     withIntermediateDirectories: true)
        }
        NSWorkspace.shared.open(Hooks.hooksDir)
    }

    // --- アクション -------------------------------------------------------

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? WatchMode else { return }
        settings.setMode(mode)
        tick()   // 即反映
    }

    @objc private func selectResHigh(_ sender: NSMenuItem) {
        settings.setResHigh(sender.representedObject as? String)
        tick()
    }

    @objc private func selectResLow(_ sender: NSMenuItem) {
        settings.setResLow(sender.representedObject as? String)
        tick()
    }

    @objc private func relinkFromMenu() { relink(source: "menu") }

    /// 外部ディスプレイの映像リンクを張り直す。失敗の理由は display 側がログに出す
    private func relink(source: String) {
        writer.log("-- relink requested (\(source))")
        switch display.relink() {
        case .ok: writer.log("-- relink done")
        case .deferred: writer.log("-- relink skipped (display not ready)")
        case .failed: writer.log("!! relink failed")
        }
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(writer.directory.appendingPathComponent("watch.log"))
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(settings: settings) { [weak self] in self?.tick() }
        }
        settingsWindow?.show()
    }
}
