# PDFBinder

複数の画像・PDFファイルを結合して1つのPDFを作成するmacOSネイティブアプリ（SwiftUI + PDFKit）。

## 主な機能

- 画像（PNG / JPEG / HEIC など）とPDFの複数読み込み（ファイル選択・ドラッグ＆ドロップ、追加時は名前の昇順）
- 読み込んだファイルをツールバーから一括クリア（元ファイルは削除しない）
- ドラッグによる自由な並び替え＋選択中の項目にチェックが付くソートメニュー
- 表示中のページだけを読み込む高速ライブプレビュー（画像は2048px上限で縮小）
- JPEG・PNGの圧縮データを無変換でPDFへ埋め込む高速・無劣化の書き出し（写真の位置情報などのメタデータは除去）
- 書き出しに必要な部品の事前準備と、並べ替え後の再利用
- 画像ページを「原寸」（初期値）／「A4に収める」から選択
- 進捗ウインドウを表示しながら1つのPDFとして書き出し（同一内容の再保存は完成データを再利用）
- ファイルを開く（⌘O）・PDFを作成（⌘S）のメニュー操作
- 新しい版の自動確認（1日1回）と、アプリ内からのワンクリック更新（[Sparkle](https://sparkle-project.org/)を使用）

## 動作環境

- macOS 14 (Sonoma) 以降
- ビルドには Xcode 16 以降

## アプリのビルド

```bash
./scripts/build_app.sh
open dist/PDFBinder.app
```

生成物は `dist/PDFBinder.app` です。Intel MacとApple Siliconの両方で動作するUniversal Binaryとして、ローカル実行用にアドホック署名されます。

## 開発とテスト

```bash
swift build
swift test
.build/debug/PDFBinder
```

または `Package.swift` をXcodeで開いて実行できます。

## 配布用DMGの作成

```bash
./scripts/build_dmg.sh
```

`dist/PDFBinder-<版番号>.dmg` が生成されます。版番号は `Resources/Info.plist` から読み取ります。DMGにはUniversal版アプリ、使い方ガイド、初回起動準備AppleScript、Applicationsフォルダへのショートカットが含まれます。

初回起動準備AppleScriptは、`/Applications/PDFBinder.app` の隔離属性だけを解除します。Mac全体のGatekeeper設定は変更しません。

## 新しい版の公開

公開すると、利用中のアプリ（1.1.0以降）へ更新のお知らせが届きます。

1. `Resources/Info.plist` の `CFBundleShortVersionString`（表示用の版番号）と `CFBundleVersion`（必ず前回より大きい整数）を上げる
2. `Distribution/release-notes/<版番号>.md` に更新内容を書く。更新画面とGitHub Releasesの両方に表示される
3. 変更をコミットし、配布物を作る

   ```bash
   ./scripts/release.sh prepare
   ```

4. 同じコミットをGitHubの `main` へpushし、公開する

   ```bash
   ./scripts/release.sh publish
   ```

更新ファイルは、このMacのログインキーチェーンにある署名鍵（アカウント名 `jp.pdfbinder.app`）で署名します。**この秘密鍵を失うと、配布済みのアプリへ更新を届けられなくなります。** 控えはリポジトリの外に保管し、公開しないでください。

## 開発引き継ぎ

実装状況・アーキテクチャ・残作業は [HANDOFF.md](HANDOFF.md) を参照。
