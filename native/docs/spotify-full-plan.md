# MyMusic Spotify全機能＋操作感革新 計画（2026-12-17）

調査3方向（Spotify全機能棚卸し／モバイル操作感／現行コード監査）完了。
結論：Spotify体験の大半は履歴ログ＋YTMラジオ(RDAMVM)＋iTunes JPメタデータ＋ローカル生成で再現可能。
不可能：真のConnect、友達の再生中、Messages、公開プロフィール、ポッドキャスト、CarPlay/Watch。
Liquid Glassは無理に使わない（依存は2ボタンのみ、剥がす）。

## フェーズ1 操作感の核
- 触覚フィードバック全面（sensoryFeedback）
- expandedHitArea修正＋チップ44pt
- ジャケット/ミニプレイヤー横スワイプ曲送り（左=次/右=前、速度判定＋方向ロック）、全画面下スワイプ閉じ
- ミニ→全画面 matchedGeometry遷移
- シークバー自前化（掴むと拡大、速度段）
- 曲行スワイプ（右=キュー追加/次に再生、左=削除等）
- ホームチップ/カテゴリタイル無反応修正
- Liquid Glass 2ボタン自前化

## フェーズ2 Spotifyらしさ本体
- キュー画面（並び替え/削除/次に再生/履歴）＋再生履歴ログ基盤
- Autoplay＋曲ラジオ（YTM RDAMVM）
- スリープタイマー
- Liked Songs一覧、ライブラリ フィルタ/並び替え/ピン/グリッド
- アーティスト/アルバムページ、フォロー、新着検出
- 検索強化（サジェスト、スケルトン、歌詞検索、チャート、ジャンル棚、演算子）
- 歌詞タップシーク統一、全画面歌詞に前/次/お気に入り/復帰ボタン、歌詞プレビュー、共有カード

## フェーズ3 発見・推薦
- Daily Mix / Discover Weekly / Release Radar / daylist（ローカル生成）
- Smart Shuffle / Enhance / プレイリストおすすめ
- On Repeat / Listening stats / Wrapped
- EQ（VolumeBoostTap拡張）、Fewer repeatsシャッフル
- 歌詞翻訳（Apple Translation）、Canvas代替（MV/アニメーション）
- AI DJ（推薦＋TTS）
- 設定群（プライベートセッション、データセーバー、オフラインモード、音質設定）

## フェーズ4 要検証・高コスト
- クロスフェード/ギャップレス
- ウィジェット/Live Activity/App Shortcuts（サイドロード署名検証が先）
- プレイリストフォルダ、共同編集/Blend代替、Jam簡易版（Supabase前提）

進め方：フェーズごとに実装→push→ビルド成功確認→報告。推測修正の繰り返し禁止、エラー行を取ってから直す。

## 実装記録（2026-12-17）
- フェーズ1 v0.27 build51 / フェーズ2 v0.28 build52 / フェーズ3 v0.29 build53（型推論タイムアウト修正込み）/ フェーズ4 v0.30 build54
- フェーズ4内訳：クロスフェード（0〜12秒、2系統プレイヤー）／ギャップレス（次曲先読み）、
  ウィジェット（ディープリンク・ランチャー。App Groupは無料署名の不確実さ回避のため不使用）、
  Live Activity/Dynamic Island、App Shortcuts、プレイリストフォルダ、
  プレイリスト書き出し/取り込み/Blend（共同編集代替）。JamはSupabase未作成のため対象外
