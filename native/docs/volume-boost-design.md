# MyMusic 音量ブースト／音量統一 設計（2026-12-16）

## 目的
YouTube Musicの曲がライブラリのファイルより小さく聞こえる問題を、
曲ごとの音量差も含めて揃えながら持ち上げる。

## 前提（調査結果）
- 現行コードに再生音量を下げる処理はない。ストリーミングはAVPlayer、
  ローカルはAVAudioPlayerで、どちらも素の音源をそのまま鳴らしている。
- AVPlayer/AVAudioPlayerのvolumeは1.0が上限で、それ以上は上げられない。
- YouTubeのplayer応答には音量情報がある：
  - format単位の loudnessDb
  - playerConfig.audioConfig の loudnessDb / perceptualLoudnessDb /
    trackAbsoluteLoudnessLkfs / loudnessTargetLkfs
  - loudnessDb = perceptualLoudnessDb - loudnessTargetLkfs（目標は概ね-14、
    クライアントにより異なる場合があるため応答の目標値を優先する）
- MyMusicの高速抽出は既にInnerTube /player応答を読んでいるので、
  追加リクエストなしで音量情報を取れる。YouTubeKit経路では取れない場合がある。

## 方式
MTAudioProcessingTapをAVPlayerItemのaudioMixに付ける。
サンプルへ直接ゲインを掛けるので1.0超のブーストができ、
AVPlayerのバッファリング・バックグラウンド・ロック画面はそのまま使える。

### ゲイン計算
- 曲のラウドネス(LUFS) = loudnessTargetLkfs + loudnessDb
  （perceptual/trackAbsoluteがあればそちらを優先）
- 目標ラウドネス：既定 -11 LUFS（設定で変更可）
- ゲイン(dB) = clamp(目標 - 曲のラウドネス, -6, +8)
- 音量情報が無い曲（Qobuz、ローカル、YouTubeKit経路）：
  ユーザー設定の固定ブースト（既定 +3dB）を適用
- 曲切替時は20ms程度でゲインをなめらかに移行（プチノイズ防止）

### 音割れ防止
- ソフトリミッター：ピークが -1dBFS を超えないよう
  エンベロープフォロワーでゲインを抑える（アタック即時、リリース約50ms）
- 単純なtanhクリップは低音が歪みやすいので使わない

### ローカル再生の統一
- ローカルもAVAudioPlayerからAVPlayer（ファイルURL）に寄せ、同じタップを通す
- 対応形式：MP3/M4A/WAV/FLAC/ALAC。Opus/WebMのローカルファイルは
  従来経路にフォールバック
- 終了検知・シーク・Now Playingはストリーミング経路と共通化

### 保存
- YTMから取り込んだ曲は loudnessDb をTrackに保存（任意フィールド、
  旧library.jsonと互換）し、オフライン再生でも同じゲインを適用

## 設定UI
- 音量を揃える（ON/OFF、既定ON）
- ブーストの強さ（弱/標準/強 = 目標 -13/-11/-9 LUFS）
- 設定画面に現在の曲のゲイン表示（デバッグ兼用）

## 変更ファイル
- 新規 Services/VolumeBoostTap.swift（タップ＋リミッター＋ゲイン平滑化）
- Services/YouTubeService.swift（StreamChoiceにloudnessDb追加、応答解析）
- Models/PlayerManager.swift（タップ装着、ローカルAVPlayer化、ゲイン適用）
- Models/Track.swift（loudnessDb任意フィールド）
- Views/SearchLibraryImportViews.swift（設定UI）

## 検証
- ビルド成功だけでは完了にしない。実機でA/B確認：
  小さい曲が上がる／大きい曲が割れない／曲送りで音量が跳ねない／
  バックグラウンド・ロック画面・シークが壊れない
- AirPlay時はタップが効かない可能性がある（未検証、実機確認項目）
- iPhone 12でCPU負荷が再生開始速度を落とさないこと

実装メモ（2026-12-16）：v0.26 build50として実装。
