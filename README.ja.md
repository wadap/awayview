[English](README.md)

# AwayView

外出先から Mac に画面共有しているあいだだけディスプレイ解像度を自動で下げ、
切断した瞬間に元へ復帰するメニューバーアプリ。

狙いは帯域削減ではない。外出先の小さい画面（移動中の iPad、カフェのノート PC）
から見ると、デスクトップのネイティブ解像度は文字が小さすぎて読めない。
AwayView は Mac 側の解像度を下げて文字を大きくし、離れたら元に戻す。

## 仕組み
- メニューバーアプリが sysctl 経由で監視ポート（既定 5900 = macOS 画面共有 と
  7455 = [Sill](https://getsill.app) の Remote Access。iPhone / iPad 向け）への
  ESTABLISHED な TCP 接続をポーリングする — root 不要・シェルアウト不要
- 接続元アドレスが設定済みの CIDR 範囲（既定: Tailscale の範囲
  `100.64.0.0/10` + `fd7a:115c:a1e0::/48`）に含まれる場合、短い settle delay の
  あと低解像度へ切り替える
- 切断時は以前の（＝「ホーム」）解像度へ復帰する。ホーム解像度は自動学習され、
  ディスプレイのスリープ中に誤学習しないようガードされている

## 動作環境
- macOS 13 以降 / Apple silicon・Intel いずれも可
- ソースからビルドするには Xcode toolchain（`swift build`）が必要

## インストール

### Homebrew
    brew tap wadap/tap
    brew trust --tap wadap/tap    # Homebrew 6 以降、サードパーティ tap に必要
    brew install --cask awayview

または [Releases](https://github.com/wadap/awayview/releases) から
notarize 済みアプリをダウンロード。

### ソースから
    git clone https://github.com/wadap/awayview && cd awayview
    make install       # dist/AwayView.app をビルドし ~/Applications へコピー、起動

## メニュー
🏠 ホーム / 💻 低解像度 / 📌 高解像度に固定中 / 📌💻 低解像度に固定中 / ⚠️ 対象ディスプレイなし。
モード: 自動判定 / 高解像度（ホーム）/ 低解像度（外出）。
固定は、リモート接続が次に始まるか終わるまで。そこで自動判定へ戻る。
リモート中に固定した低解像度が、切断後の手元に残ることはない。
高解像度・低解像度それぞれに解像度選択メニューあり。

メニューには動作中の版も出る。GitHub の Releases を 1 日 1 回と手動で確認し、
Homebrew で入れている場合は `brew upgrade` のコマンドを渡すだけ、それ以外の
経路で入れている場合は notarize 済みビルドを取得して署名を検証し、置き換えて
再起動する。低解像度で動作中は更新を開始しない。先にホーム解像度へ戻すこと。
ダウンロード中に低解像度へ切り替わった場合は、新しい版を適用したうえで再起動はせず、
次回起動時から新しい版になる。自動確認は設定でオフにできる。

## 設定
メニュー → 設定…: 監視ポート（カンマ区切りで複数）、リモート CIDR 範囲（1 行 1 件。空リストで自動切替
を無効化）、ログイン時に起動。変更は数秒以内に反映される。

## フック
`~/.config/awayview/hooks/on_low.d/` と `on_high.d/` に置いた実行可能ファイルが、
切り替え成功のたびに名前順で実行される。失敗はログに記録されるだけで
watcher の動作は止めない。

メニュー → フック にイベントごとの一覧が出て、有効なものにチェックが付く。各フックの
サブメニューには、起動してからの直近の実行結果、有効（実行ビットの付け外し。`chmod` と
同じ）、いま実行、Finder に表示 がある。直近の実行が失敗したフックには ⚠️ が付く。
フックの追加と削除はファイルの追加と削除で行う（フックのフォルダを開く）。

## 観測ファイル
`~/.local/state/awayview/state`（現在の STATE/REMOTE_IP/CHANGED_AT）と
`~/.local/state/awayview/watch.log`。

## アンインストール
    make uninstall     # またはメニューから終了し ~/Applications/AwayView.app を削除
「ログイン時に起動」を有効にしていた場合は、先に設定でオフにすること。

## ライセンス
MIT
