# Launcher

[English](README.en.md)

Launcher は、ポインタがあるディスプレイにアプリ一覧を表示する macOS 用のランチャーです。

## 使い方

- F4 キー、またはトラックパッドで4本指をつまむ操作で開きます。
- F4、Esc、空白部分のクリック、または4本指を広げる操作で閉じます。
- 左右のスワイプ、ドラッグ、矢印キー、または画面下部の丸印でページを切り替えます。
- 開くたびにアプリ一覧をバックグラウンドで確認し、変更があれば操作の終了後に反映します。

表示中に macOS のデスクトップ切り替えジェスチャや画面上端のクリックを抑止するには、システム設定で Launcher にアクセシビリティの許可を与えてください。

## 表示トラブルのログ

Launcher の画面が表示されない場合、ウインドウの状態と再試行の結果を `~/Library/Logs/Launcher/Launcher.log` に記録します。正式版でも記録され、最初の異常時にファイルが作成されます。Finder で `⌘⇧G` を押し、`~/Library/Logs/Launcher` を入力するとログを確認できます。ファイルが 512 KiB を超える前に、直前のログを `Launcher.previous.log` として保存します。

## 動作環境とビルド

- Apple Silicon 搭載の Mac と macOS 26.0 以降が必要です。
- プロジェクトを開けるバージョンの Xcode で `Launcher.xcodeproj` を開き、`Launcher` スキームを選択します。
- Xcode から実行する場合は、Signing & Capabilities で自分のチームを選択してください。ローカル専用の `LocalSigning.xcconfig` に `DEVELOPMENT_TEAM = 自分のチームID` を設定する方法もあります。
- 4本指ジェスチャには macOS の非公開フレームワークを使用しています。OS のバージョンによって動作が変わる可能性があります。
