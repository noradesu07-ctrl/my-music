# MyMusic Native

Spotifyの密度 × Apple Musicの余白・歌詞 × Liquid Glass のハイブリッドUIを目指す
ネイティブiOSアプリ（SwiftUI / iOS 26）。

## v1 の中身
- Liquid Glassタブ（ホーム / 検索 / ライブラリ / 取り込み）
  - `tabBarMinimizeBehavior(.onScrollDown)` + `tabViewBottomAccessory` ミニプレイヤー（expanded/inline 2形態）
- ホーム：挨拶・チップ・2列ショートカット・横棚
- 検索：白バー＋カテゴリタイル＋絞り込み
- ライブラリ：曲リスト（デモ6曲入り）
- 取り込み：ファイルピッカー（MP3/M4A/WAV/LRC）→ Documentsへコピー、メタデータ読み取り、同名LRC読み込み
  - YouTubeリンク欄はUIのみ（抽出は次バージョン）
- 再生画面：ジャケット色グラデーション、シーク、シャッフル/リピート（ドット＋repeat.1）、いいね
- 歌詞カード＋全画面歌詞（距離ぼかし・自動追従・手動スクロールで停止・行タップでシーク）
- AVAudioPlayer再生、バックグラウンド再生、ロック画面操作（MPRemoteCommandCenter / NowPlayingInfo）

## ビルド
GitHub Actions（`.github/workflows/build.yml`）が macOS ランナーで
未署名IPAをビルドしてアーティファクトに上げる。シミュレータのスクリーンショットも撮る。
署名はSideStore（無料Apple ID、7日更新）で行う想定。

## 次の段階
1. YouTube抽出（YouTubeKit）＋候補/歌詞自動取得
2. 波形トリミング（自動提案＋手動）
3. 端末内タイミング修正（Demucs + MMS-FA CoreML、初回DL）
4. ジャケット画像の実表示・色抽出
