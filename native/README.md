# MyMusic Native

Spotifyの密度 × Apple Musicの余白・歌詞 × Liquid Glass のハイブリッドUIを目指す
ネイティブiOSアプリ（SwiftUI / iOS 26）。タグ付けソフトとプレイヤーを統一し、
取り込みから候補・歌詞・タイミング修正まで端末内で完結する（PC不要）。

## v0.3 全機能

### 再生・UI
- Liquid Glassタブ（ホーム / 検索 / ライブラリ / 取り込み）
  - `tabBarMinimizeBehavior(.onScrollDown)` + `tabViewBottomAccessory` ミニプレイヤー（expanded/inline 2形態、進捗ヘアライン）
- ホーム：挨拶・チップ・2列ショートカット・横棚（最近聴いた曲 / お気に入り / 最近追加 / おすすめ）
- 検索：白バー＋カテゴリタイル＋最近の検索、曲名/アーティスト/アルバム/歌詞全文検索
- ライブラリ：チップ切替（すべて / プレイリスト / お気に入り / 最近追加）、
  プレイリスト作成・削除・2x2コラージュ、お気に入り固定プレイリスト、長押しメニュー
- 再生画面：ジャケット実画像・色グラデーション、シーク、シャッフル/リピート（ドット＋repeat.1）、
  いいね（永続化）、…メニュー（編集 / プレイリスト追加）
- 歌詞カード＋全画面歌詞（距離ぼかし・自動追従38%・手動スクロールで停止・行タップでシーク、オフセット反映）
- AVAudioPlayer再生、バックグラウンド再生、ロック画面操作＋ジャケット表示、シーク対応

### 取り込み（統一パイプライン）
- **YouTubeリンク**：YouTubeKit（SPM）で端末内抽出 → m4aダウンロード（PC不要、リモートフォールバック不使用）
  - oEmbedでタイトル取得、「Artist - Title」推測＋MV表記除去
- **ファイル**：MP3/M4A/WAV/LRCピッカー → 1曲ずつ候補選択画面（ジャケット/タイトル/アーティスト/アルバム/年、スキップ可）
  → 歌詞ソース表示＋プレビュー → 確認してから登録。埋め込みメタデータ・ジャケット・同名LRC読み取り
- **初回起動**：デモ曲なしの空ライブラリ（空状態表示）。v0.2以前のデモ曲は移行時に除去
- **候補検索**：iTunes Search API（JP）、スコアリングで自動選択、確認画面で選び直し可能、ジャケット600px取得
- **歌詞取得**：LRCLIB（exact→search）→ LiriQo `full=1`（QQ/PetitLyrics等、単語同期は行グループ化）
  → lyrics.ovh。クレジット行（作詞/作曲/詞：等）除去、タイトル変種リトライ
- **波形トリミング**：AVAssetReaderで波形表示、無音検出＋歌詞初行から自動提案、ドラッグハンドルで手動調整、
  AVAssetExportSessionで書き出し、歌詞時刻もシフト
- **タグ埋め込み**：MP3へID3v2.3自前書き込み（TIT2/TPE1/TALB/TYER/TRCK/TCON/APIC/USLT/SYLT）、
  同名 .lrc サイドカーも出力。m4aはタグ書き込み不可のためライブラリJSON＋LRCで保持
  - MP3エンコードはLAME xcframework未同梱のため m4a 保持が既定（`AudioTools.encodeMP3` は差し替え口）
- **曲編集**：基本情報編集、候補再検索・適用、歌詞再取得、タイミング手動補正（±5秒スライダー）、削除

### AIタイミング修正
- `AlignmentService`：Demucs vocals-only CoreML + MMS-FA CoreML 逐次実行の設計
  （モデルはIPA同梱せず初回DL、同時ロード禁止で4GB RAM対策、ローマ字化はCFStringTokenizer）
- 現状：ダウンロード基盤＋手動オフセットまで実装。モデル配布URL確定後に推論を有効化
  （MMS-FA重みはCC BY-NC＝個人利用前提）

### その他
- アプリアイコン（緑レコード、1024px）：バイナリPNGはコネクタでpushできないため、
  pbxprojのビルドフェーズ `Generate App Icon` が `scripts/generate-icon.py`（標準ライブラリのみ）で
  ビルド前に `icon-1024.png` を生成する。ワークフロー編集不要
- ライブラリ/プレイリストJSON永続化、再生回数・最近聴いた曲記録
- ファイル共有有効（Documentsをファイルアプリから参照可能）

## ビルド
GitHub Actions（`.github/workflows/build.yml`）が macOS ランナーで
未署名IPAをビルドしてアーティファクトに上げる。シミュレータのスクリーンショットも撮る。
署名はSideStore（無料Apple ID、7日更新）で行う想定。
SPM依存：YouTubeKit（alexeichhorn、MIT）。

## 注意
- YouTube抽出はYouTube側の変更で壊れることがある（YouTubeKit更新で追随）
- 取得音声はAAC 128kbps m4aが実質上限（OpusはAVFoundationで再生不可のため取らない）
- App Store公開は想定せず、サイドロード個人利用前提
