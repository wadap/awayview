# AwayView

外出先からリモート接続 (既定: Tailscale 経由の画面共有) したときだけ解像度を
下げ、切断で元に戻す。狙いは帯域削減ではなく「小画面で文字を大きく見る」こと。

- 表示まわり (CoreGraphics を呼ぶ経路) にはユニットテストが届かない。変えたら
  実機で確かめる。手段は `.build/release/AwayView --help` に並ぶ CLI
- リリース: `make release VERSION=x.y.z` → push → `make publish VERSION=x.y.z` →
  wadap/homebrew-tap の `Casks/awayview.rb` の version と sha256 を更新
