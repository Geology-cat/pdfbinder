# PDFBinder 実装引き継ぎドキュメント

macOSネイティブ（SwiftUI + PDFKit）の「画像・PDF結合アプリ」。
**設計と基盤（コア機能一式）は実装・ビルド検証済み**。本ドキュメントは残作業をCodexへ引き継ぐためのもの。

## 0. Codexでの完成状況（2026-08-05）

本引き継ぎ後、製品完成に必要なP1とP2のパッケージング作業を実施済み。

- 画像ページの「A4に収める／原寸」切替を実装
- 書き出し完了通知と「Finderで表示」を実装
- 「ファイルを開く…」（⌘O）と「PDFを作成…」（⌘S）を実装
- PDFKit処理をプレビュー用と書き出し用の2本の直列キューへ集約
- 混在PDF・画像、順序、A4、原寸、自然順ソートの自動テストを追加
- 1回の操作で追加した複数ファイルを名前の昇順で自動整列
- 画像ページの初期値を「原寸」に変更
- PDF結合・書き出しのページ単位進捗ウインドウを実装
- 読み込んだファイルを一括で取り除く「すべてクリア」をツールバーへ追加
- ソートメニューで現在選択中の項目へチェックマークを表示
- 表示中のページだけを2048px以内へ縮小して読み込むプレビューを実装（書き出しは原寸品質）
- 画像の直接埋め込みと並列可逆圧縮による書き出しを実装（2026-12-27）
- 完成PDFの部品をファイル単位で保持し、並べ替え後も再利用
- Sparkle 2による自動更新と、公開用スクリプト `scripts/release.sh` を追加（2026-12-27）
- Intel Mac／Apple Silicon両対応のUniversal `.app` ビルドを実装
- Info.plist、アプリアイコン、アドホック署名、起動確認まで完了

完成済みアプリは `dist/PDFBinder.app`。再ビルドは `./scripts/build_app.sh` で行う。
P3のページ編集・Undo/Redo・圧縮などは、完成条件には含めず将来の機能拡張として残している。

## 1. プロジェクト概要

- **目的**: 複数の画像・PDFファイルを読み込み、自由に並び替えて1つのPDFに結合するMacアプリ
- **技術スタック**: Swift 5 / SwiftUI / PDFKit / ImageIO / QuickLookThumbnailing / SwiftPM
- **対応OS**: macOS 14 (Sonoma) 以降
- **ビルド確認済み環境**: Xcode 16.4, Swift 6.1.2（2026-07-14時点）

### ビルド・実行方法

```bash
# CLIから
swift build
.build/debug/PDFBinder

# Xcodeから
# Package.swift をXcodeで開き、PDFBinderスキームを実行
```

## 2. アーキテクチャ（MVVM）

```
Sources/PDFBinder/
├── PDFBinderApp.swift              # @main エントリーポイント（WindowGroup）
├── Models/
│   ├── SourceItem.swift            # 読み込みファイル1件のモデル（種別・サイズ・ページ数）
│   └── SortOption.swift            # ソート方法の定義とソートロジック
├── ViewModels/
│   └── MergeListViewModel.swift    # 唯一のViewModel。リスト管理・プレビュー生成・書き出し
├── Services/
│   ├── PDFComposer.swift           # プレビュー合成・書き出しの窓口とPDFKitによる従来方式
│   ├── ExportEngine.swift          # 完成PDFの部品の作成・保持・再利用
│   ├── EmbeddedImage.swift         # 画像を再描画せずに埋め込める形へ変換
│   ├── ParallelDeflate.swift       # 可逆圧縮（zlib）の並列化
│   ├── PDFKitBase.swift            # PDFKitの出力を組み替え可能な部品として読み取る
│   ├── PDFAssembler.swift          # 部品を指定順に並べて1つのPDFにし、保存する
│   ├── PreviewImagePage.swift      # 表示時に画像を読むプレビュー用ページとLRUキャッシュ
│   ├── PDFCompositionSupport.swift # 合成条件キー・キャンセルトークン・キャッシュ統計
│   ├── ThumbnailService.swift      # QuickLookによるサムネイル生成＋キャッシュ
│   └── AppUpdater.swift            # 新版の確認・更新（Sparkle）。書き出し中は再起動を待たせる
└── Views/
    ├── ContentView.swift           # ルート。HSplitView（左リスト／右プレビュー）＋ツールバー
    ├── FileListPane.swift          # 左ペイン：一覧・行ビュー・D&D追加・空状態
    └── PreviewPane.swift           # 右ペイン：PDFKitView（NSViewRepresentable）
```

### データフロー

1. ファイル追加（`NSOpenPanel` または Finderからのドロップ）→ `SourceItem.make(from:)` で検証・生成
2. `MergeListViewModel.items` の `didSet` → 40msデバウンス（初回は待たない）→ `PDFComposer.composePreview` → `previewDocument` 更新。画像の寸法だけを先に読み、画素は表示時に読む。並行して書き出しの部品を準備する
3. 並び替えなどで条件が変わると、旧プレビューへ協調キャンセルを通知して不要なページ処理を停止
4. 「PDFを作成」→ 準備済みの部品を引き継ぎ、足りない分だけを作って保存

### 設計上の判断

- **items配列の順序 = 結合順**。ソートは配列を並び替えるだけの操作なので、ソート後の手動ドラッグ並び替えも自然に可能（要件どおり）
- **名前ソートは `localizedStandardCompare`**（Finderと同じ自然順。`2.png` < `10.png`）
- **追加時の自動ソートは新しく追加したまとまりだけ**に適用し、既存ファイルの手動順序は維持
- **画像プレビューは2048px上限**。元のページ寸法を維持し、完成PDFだけ原寸画像から生成する
- **JPEGと透過なしPNGは圧縮データを無変換で埋め込む**。画質は劣化せず、EXIFの回転は配置行列で表す。EXIF・GPSなどのメタデータは埋め込まない
- **HEICや透過PNGは全コアで可逆圧縮**する。HDR写真は16bitのまま保持する。同時に展開する量はメモリ量に応じて制限する
- **PDFどうしの結合はPDFKitに任せる**。その出力の後ろへ画像を書き足し、ページ一覧だけを作り直すため、並べ替えでPDFKitの処理をやり直さない
- **確実に扱えない入力は従来方式へ切り替える**（CMYK JPEG、複数画像を含むTIFF、壊れたJPEGなど）。`PDFKitBase` はPDFKitの出力専用で、任意のPDFを読むパーサーではない
- **キャッシュのキーはパス・サイズ・更新日時・inode**。書き出しのたびに確認するため、追加後に変更されたファイルも最新の内容になる
- **プレビュー画像のキャッシュはLRU方式で256MBまで**。圧縮済み画像が256MBを超えた分は一時ファイルへ退避する
- **プレビューと書き出しは別々の直列キュー**で動き、互いに待たせない
- **PDFページは `copy()` してから挿入**（元ドキュメントとの所有権問題を回避）
- **自動更新はGitHub Releasesの最新リリースにある `appcast.xml` を読む**。最新リリースに `appcast.xml` がないと全利用者の更新確認が失敗するため、公開は必ず `scripts/release.sh` で行う
- **更新の正当性はEdDSA署名で確認する**。アプリはアドホック署名で開発元を証明できないため、`Info.plist` の `SUPublicEDKey` と対になる秘密鍵が唯一の根拠になる。鍵とバンドルIDは変更しない
- 画像のページ寸法は `NSImage.size`（解像度情報を反映したポイント数）に従う

## 3. 実装済み機能（動作確認レベル）

| 機能 | 状態 |
|---|---|
| 複数ファイル読み込み（オープンパネル / D&D） | 実装済み・ビルド検証済み |
| 追加した複数ファイルの名前昇順ソート | 実装済み・自動テスト済み |
| 対応形式判定（PDF + `UTType.image` 準拠全形式）・非対応スキップ通知 | 実装済み |
| ドラッグによる手動並び替え（`onMove`） | 実装済み |
| ソート6種（名前↑↓・更新日時↑↓・サイズ↑↓）、選択中チェック、ソート後の手動並び替え | 実装済み・自動テスト済み |
| 結合PDFの高速ライブプレビュー（縮小・LRUキャッシュ・協調キャンセル） | 実装済み・自動テスト済み |
| PDF書き出し（保存パネル → Finder表示・同一内容の完成データ再利用） | 実装済み・自動テスト済み |
| PDF結合・書き出しの進捗ウインドウ | 実装済み・自動テスト済み |
| サムネイル表示（QuickLook、キャッシュ付き） | 実装済み |
| 選択削除（ツールバー / Deleteキー）・すべてクリア | 実装済み・自動テスト済み |
| エラーアラート、空状態表示、ドロップハイライト | 実装済み |

**注意**: `swift build` 成功と起動確認まで実施済み。**実ファイルでのE2E操作確認（D&D・ソート・書き出し）は未実施**なので、最初に一通り手動確認すること。

## 4. 残作業（優先度順）

### P1: 動作確認と仕上げ

1. **E2E手動テスト**: 画像（PNG/JPEG/HEIC）とPDFを混在追加 → 並び替え → ソート → 書き出し、の一連を確認
2. **書き出し完了のフィードバック改善**: 現在は完了アラートとFinder表示。必要に応じて通知やトーストを検討

### P2: アプリとしてのパッケージング

4. **.appバンドル化**: SwiftPM実行形式のままでは配布不可。以下のいずれかで対応
   - Xcodeで新規App projectを作成し `Sources/PDFBinder/` を取り込む（推奨・最も確実）
   - XcodeGen（`project.yml`）や `swift bundler` の利用
   - Info.plist には `CFBundleName`, `NSHumanReadableCopyright` 等を設定。アイコン（AppIcon）作成も必要
5. **サンドボックス対応**（App Store配布や公証をする場合）: `com.apple.security.files.user-selected.read-only` エンタイトルメント。D&Dで受け取ったURLへの継続アクセスにはsecurity-scoped bookmarkが必要になる点に注意
6. **ウィンドウ復元・メニュー整備**: 「ファイル > 開く…」(⌘O)、「保存」(⌘S) をCommandsで追加（`PDFBinderApp.swift` にプレースホルダあり）

### P3: 機能拡張（余力があれば）

7. **ページ単位の操作**: PDF内の特定ページのみ抽出・削除・回転（`SourceItem` を「ファイル」から「ページ範囲」を持つモデルに拡張）
8. **Undo/Redo**: `UndoManager` 連携（並び替え・削除の取り消し）
9. **大量ファイル対策**: プレビューの差分更新、サムネイルの`NSCache`化
10. **書き出しオプション**: 圧縮品質、パスワード保護（`PDFDocumentWriteOption`）
11. **ドラッグでFinderへ書き出し**（リストからのドラッグアウト）
12. **単体テスト**: `SortOption.sorted` と `PDFComposer.compose` はロジックが純粋なのでテスト追加が容易

## 5. 既知の制約・注意点

- **PDFKitのスレッド安全性**: PDFKitは厳密にはスレッドセーフ保証がない。プレビュー用と書き出し用の直列キューは別々の `PDFDocument` だけを扱い、同じ文書を複数スレッドから触らない。この原則を崩さないこと（競合させる耐久試験226回で不一致なし、2026-12-27）
- **Swift 6言語モードは未使用**（tools-version 5.10）。Strict concurrencyを有効にすると `PDFDocument`（non-Sendable）の受け渡しで警告が出るため、移行時は `@unchecked Sendable` ラッパー等の対応が必要
- **同一ファイルの複数回追加は許容**する設計（`id: UUID` で区別）
- `ThumbnailService` のキャッシュはURLキーの単純なDictionary。ファイル内容が変わっても更新されない
- プレビューの `PDFKitView.updateNSView` はドキュメント差し替え時にスクロール位置がリセットされる（`===` 比較で同一時のみ回避）

## 6. UIデザイン方針

- **標準的なmacOSアプリの作法に従う**: システム標準コントロール、SF Symbols、`ContentUnavailableView`、ツールバー配置（左：追加/削除/並び替え、右：主要アクション「PDFを作成」をprominent表示）
- レイアウト: `HSplitView`。左ペイン340–520pt、右プレビューは可変。最小ウィンドウ 900×560
- リスト行: 結合順の番号 + サムネイル(40×52) + ファイル名 + メタ情報（種別・ページ数・サイズ）+ ドラッグハンドル
- ダークモードはシステムセマンティックカラーのみ使用しているため自動対応
- 文言はすべて日本語。コード内コメントも日本語（ユーザーのCLAUDE.md規約）

## 7. コーディング規約

- 会話・コメント・コミットメッセージは日本語
- ViewModelは `@MainActor`。重い処理（PDF合成）のみ `Task.detached`
- Viewは状態を持たずViewModel経由で操作（行のサムネイル `@State` のみ例外）
