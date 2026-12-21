# Otomado（音窓）

Windowsのあの縦フェーダーを、Macのメニューバーに。

*The classic Windows-style volume mixer for your Mac menu bar. One Swift file, no dependencies. [English below](#english)*

<img src="docs/screenshot.png" width="292" alt="出力デバイスとアプリごとの縦フェーダーが並ぶOtomadoの画面">

- **縦フェーダー**：全体の音量とアプリごとの音量が横に並び、レベルメーターも動きます
- **1ファイル**：コードは[`main.swift`](main.swift)だけ。外部ライブラリも仮想オーディオドライバも使いません
- **それだけ**：音量、ミュート、設定の記憶。イコライザーなどはありません

## インストール

macOS 14.2以降と、Appleの開発ツール（Command Line Tools）が必要です。なければ、スクリプトがインストール画面を開きます。

ターミナルに次を貼り付けます。

```
git clone https://github.com/kanade-shiratani/Otomado.git
cd Otomado
bash build.sh
```

gitを使わない場合は、ページ上部の緑の「Code」ボタンから「Download ZIP」を選んで展開し、そのフォルダの中で`bash build.sh`を実行してください。

手元でビルドして`~/Applications`に入れ、起動します。「システムオーディオの録音」を許可したら、メニューバーのつまみ型アイコンをクリックしてください。

## なぜ録音の許可が必要？

macOSには、他のアプリの音量を直接変える機能がありません。そこでOtomadoは、アプリの音を受け取り、音量を掛けて流し直します。この「受け取る」部分に録音の許可が必要です。

音声は保存も送信もしません。通信するコードは入っていません。

音量が100%のアプリの音には手を加えません。ミキサーを開いている間は、メーター表示のために音の大きさだけを読み取ります。

## 知っておいてほしいこと

- 起動後に音を出したアプリと、音量を変えてあるアプリだけが表示されます
- ブラウザのタブごとの調整はできません
- 音量を変えたアプリの音は、わずかに遅れることがあります
- 「複数出力装置」では動かない可能性があります
- 許可状態の確認と、Safariなどの音の出どころの判定に、Appleが公開していない関数を使っています。将来のmacOSで動かなくなる可能性があります
- ビルドし直すと、録音の許可をもう一度求められます

## アンインストール

歯車メニューで「ログイン時に起動」をオフにして終了し、`~/Applications/Otomado.app`を削除します。

## English

Otomado (*oto* = sound, *mado* = window) puts per-app vertical volume faders in your Mac menu bar, like the classic Windows volume mixer. It does volume, mute and level meters, remembers your settings, and nothing else.

**Install:** requires macOS 14.2+ and Apple's Command Line Tools. Download this repository and run `bash build.sh` in its folder. It builds locally, installs to `~/Applications` and launches.

**Why it asks for system audio recording:** macOS has no direct way to change another app's volume, so Otomado receives the app's audio through a Core Audio process tap, scales it and plays it back. Audio is never saved or sent, and there is no networking code.

**Good to know:** the interface is in Japanese only. There is no per-tab control for browsers. Adjusted apps may have slight latency. Two undocumented Apple functions are used, for checking permission and for matching helper processes to their apps, so a future macOS may break them.

## License

[MIT](LICENSE)
