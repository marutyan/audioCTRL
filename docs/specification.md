# audioCTRL 技術仕様書

## 1. 概要と目的

`audioCTRL` は、MacBook Pro の内蔵スピーカー故障時などに、USB-C（DisplayPort Alt Mode）で接続した同一型番の外部ディスプレイ 2 台（Dell S2725QC × 2）へシステム音声を安定してルーティングし、キーボード音量キー連動・アプリ別音量制御・ウィンドウ位置連動の自動出力切替を提供する macOS 常駐メニューバーアプリケーションである。

### 1.1 対象環境と前提制約

| 項目 | 仕様・実測値 |
| --- | --- |
| 対象 OS | macOS 26 以降（検証環境: macOS 27.3 / Build 26C60, Apple Silicon） |
| 開発言語・ツール | Swift 6.2 以降 / CoreAudio / CoreGraphics / SwiftUI / AppKit |
| ビルド設定 | 非サンドボックス、ローカル常駐メニューバーアプリ（`LSUIElement = true`） |
| コード署名 | ローカルキーチェーンの `Apple Development` 証明書を自動検出して固定署名（未検出時のみ ad-hoc `-`）。再ビルド・再起動時の TCC 権限（アクセシビリティ・オーディオ収録）を維持する。 |
| 対象ハードウェア | Dell S2725QC × 2 台（USB-C ケーブル各 1 本で直挿し、各 2ch ステレオ出力） |
| ハードウェア制約 | macOS 27.3 の DisplayPort Audio ドライバでは、同一型番 2 台の USB-C 接続時に同時再生（Aggregate Device / 独立同時 `AudioDeviceStart` とも）すると片方が 10 秒タイムアウト（`OSStatus = 1937010544 / 'stop'`）で停止するシーソー現象が発生する（[experiment-report-dual-dell-audio.md](experiment-report-dual-dell-audio.md)）。 |
| 採用アーキテクチャ | **単一アクティブ出力切替 ＋ 自動サンプルレート復旧（B案）**。常に 1 台のディスプレイのみを出力駆動し、切替時・停止時にサンプルレートトグルでタイムラインを復旧する。 |

---

## 2. システム構成とモジュール責務

プロジェクトはコアロジック層（`AudioCTRLCore`）とアプリケーション層（`AudioCTRLApp`）の 2 ターゲット構成をとる。

### 2.1 `Sources/AudioCTRLCore/`（純粋ロジック・単体テスト対象）

| ファイル | 責務 |
| --- | --- |
| `Models.swift` | 動作モード（`OperationMode`）、左右定義（`DisplaySide`）、ルーティング結果（`ResolvedRouting`）、設定モデル（`AudioSettings`：同期音量更新 `setSynchronizedVolume` / 個別音量更新 `setIndividualVolume`・欠損キー安全デコード）を定義する。 |
| `AppSettingsStore.swift` | `AudioSettings` を `~/Library/Application Support/AudioCTRL/settings.json` へアトミックに永続化する `actor`。 |
| `Audio/AudioDSP.swift` | -36 dB 対数音量カーブ（`volumeToLinearGain`）、ミュート統合（`effectiveGain`）、左右バランス・クロスフィード・ルーティング（`routeAndMix`）、`tanh` ソフトリミッター（`softLimit`）、最大 50ms 遅延補正（`DelayLine`）を提供する。 |
| `Audio/LockFreeRingBuffer.swift` | 2ch インターリーブ `Float` 用ロックフリー SPSC（単一生産者・単一消費者）リングバッファ。アンダーラン時の滑らかなフェードアウトとオーバーラン時の最新フレーム優先破棄を行う。 |
| `Window/DisplayGeometryManager.swift` | ディスプレイ矩形配列から X 座標最小を左、最大を右として `DisplayBounds` を解決する。 |
| `Window/WindowRoutingEngine.swift` | アクティブウィンドウの中心座標と手動上書き設定（`AppRoutingOverride`）から、アプリ別ルーティングと音量キー操作対象を判定する。 |

### 2.2 `Sources/AudioCTRLApp/`（macOS 統合・CoreAudio・UI）

| ファイル | 責務 |
| --- | --- |
| `AudioCTRLApp.swift` | `NSApplicationDelegate` によるメニューバー常駐（`NSStatusBar.system.statusItem`）、画面内クランプ付きフローティング `NSPanel` の開閉、外クリック／Esc による自動閉じ。 |
| `AppCoordinator.swift` | 各サブシステム（デバイス・プロセス・ウィンドウ・Now Playing・メディアキー・エンジン）の統合制御、IO 停止監視と自動復旧、システム効果音／既定出力デバイスの追従制御。 |
| `Audio/AudioDeviceManager.swift` | CoreAudio 出力デバイス列挙、`kAudioHardwarePropertyDevices` 監視、既定出力／システム効果音出力デバイスの読み書き、テストチャイム再生（440Hz / 523.25Hz）。 |
| `Audio/DualDisplayAudioEngine.swift` | CoreAudio Process Tap（アプリ別 Tap 31 スロット＋フォールバック Global Tap）の生成、SPSC リングバッファ経由の 2ch ステレオミキシング、先行サンプルレートリセット、IO コールバック監視用カウンタ提供。 |
| `Audio/ProcessAudioMonitor.swift` | 音声出力中プロセス（`AudioAppSession`）の列挙と変更監視。 |
| `System/WindowDisplayTracker.swift` | `NSWorkspace` / `CGWindowListCopyWindowInfo` / `NSScreen` による前面ウィンドウ位置の監視。 |
| `System/MediaKeyInterceptor.swift` | `CGEventTap` による音量キー（F10/F11/F12）と `Option + Shift` 微調整の横取り。 |
| `System/NowPlayingMonitor.swift` | `MediaRemote.framework` 動的ロードによる再生中メディア情報・アートワーク監視（通常 1.5 秒、連続取得不可時は 15 秒へバックオフ）。 |
| `System/PermissionsManager.swift` | アクセシビリティ権限の確認・要求・システム設定画面起動、Audio Capture 設定画面起動、`SMAppService` によるログイン時起動設定。 |
| `UI/AudioCTRLViewModel.swift` | `@Observable` による UI バインディング状態管理と同期／個別音量操作のディスパッチ。 |
| `UI/MenuBarPopoverView.swift` | メニューバーパネルのメイン UI（モード切替、Left/Right スピーカーカード、Master Volume、Active Apps リスト、バイパスバナーの Retry 操作）。 |
| `UI/SettingsView.swift` | `Displays`（デバイス割当・テスト音・Swap L↔R・システム効果音・ログイン起動・権限）と `Audio`（チューニング）の 2 タブ設定 UI。 |
| `UI/VolumeHUDPanel.swift` | 音量変更時に表示する高コントラスト HUD パネル（`.ultraThinMaterial` と暗色オーバーレイ背景）。 |

---

## 3. 機能仕様

### 3.1 出力切替モード（Manual / Follow）

1. **Manual モード（`OperationMode.stereo`）**
   - ポップオーバー内の `Left` / `Right` カードをクリックすると、`activeDisplaySide` が即座に切り替わり、選択側のディスプレイへ出力を切り替える。
2. **Follow モード（`OperationMode.windowFollow`）**
   - 実際に音声を再生中（`isPlaying == true`）のアプリが存在するディスプレイ側を追従・維持する。片側のみに再生中アプリがある場合はその側へ切り替え、両側同時再生中または無音・通知音のみの場合は現在のアクティブ出力側を維持する（別画面のウィンドウをクリックしただけでは切り替えない）。
   - UI の Left/Right カードから直接選択した場合は、即座に出力先を切り替え、その手動指定を保持する。

### 3.2 音量制御（左右同期 ＋ UI 個別調整）

1. **基本同期動作**
   - ポップオーバーの **Master スライダー** および **キーボード音量キー（F11 / F12）** を操作すると、`AudioSettings.setSynchronizedVolume(_:)` により `masterVolume`・`leftVolume`・`rightVolume` がすべて同じ値へ同期更新される。
   - キーボード音量キーは現在のアクティブ側音量（`activeOutputSide == .left ? leftVolume : rightVolume`）を基準に増減する。
   - 1 ステップは `1.0 / 32.0`（32 段階、約 3.125% 刻み）、`Option + Shift` 併用時は `1.0 / 128.0`（1/4 ステップ、約 0.78% 刻み）で調整する。
2. **UI 個別調整**
   - Left / Right カード内のスライダーを操作した場合のみ、`AudioSettings.setIndividualVolume(_:for:)` により対象側の音量（`leftVolume` または `rightVolume`）だけが独立して変更される。
   - 個別調整後に再び Master スライダーやキーボード音量キーを操作すると、左右音量は再び揃う。
3. **ミュート動作と単一ゲイン適用**
   - 実効ゲインは二重減衰を避けるため `masterGain * sideGain` の掛け算を行わず、出力先側ごとに単一で適用する：
     - 左側: `AudioDSP.effectiveGain(volume: leftVolume, muted: masterMuted || leftMuted)`
     - 右側: `AudioDSP.effectiveGain(volume: rightVolume, muted: masterMuted || rightMuted)`
4. **音量カーブ（-36 dB 対数カーブ）**
   - `AudioDSP.volumeToLinearGain(_:)` は `0.0` 以下で厳密に `0.0`、`1.0` 以上で厳密に `1.0`、中間は `minGainDecibels = -36.0` の対数カーブ（`10^(-36*(1-volume)/20)`）を返す（`50% -> 約 0.1259 / -18 dB`、`25% -> 約 0.0447 / -27 dB`）。低音量域の下限を確保しつつ 50% 付近の音量を抑えている。

### 3.3 ディスプレイの左右識別・個体識別の仕様と制約

1. **映像（CoreGraphics）の識別**
   - `CGDisplayBounds` の X 座標により、画面配置上の左ディスプレイ・右ディスプレイを一意に特定する。
   - CoreGraphics 側では同一型番でも `CGDisplaySerialNumber` により個体識別が可能（実測例: `serial=0x304B384C` と `serial=0x304B374C`）。
2. **音声（CoreAudio）の識別と制約**
   - CoreAudio の `kAudioDevicePropertyDeviceUID` は EDID 由来で生成されるが、Dell S2725QC 2 台の環境ではシリアル番号が UID に含まれず、1 台目が `10AC72A2-0000-0000-1F24-0104B53C2278`、2 台目が末尾に `_00000000` を付与した `10AC72A2-0000-0000-1F24-0104B53C2278_00000000` となる。
   - さらに CoreGraphics の `CGDirectDisplayID` と CoreAudio の `AudioDeviceID` / `UID` を直接 1 対 1 に結びつける公開 API が存在しないため、初回自動割り当て時は UID 昇順で仮割り当てを行い、UI 上では同名デバイスに `#1` / `#2` を付与して区別する。
3. **物理左右の確定と `Swap L ↔ R`**
   - ユーザーは設定画面の `Test L`（440Hz）/ `Test R`（523.25Hz）で物理的な左右を聴覚確認し、逆の場合は `Swap L ↔ R` を押す。
   - `Swap L ↔ R` は `leftDeviceUID` と `rightDeviceUID` のみを入れ替え、`swapDisplays` は `false` に固定する（映像座標上の左右と音声デバイスの二重反転を防止するため）。
4. **片側未割り当て・未接続 UID の自動補完**
   - `leftDeviceUID` または `rightDeviceUID` のいずれかが `nil` または現在接続中のデバイス一覧に存在しない場合、内蔵スピーカー以外の 2ch 以上出力デバイスから反対側と重複しない UID を自動補完する。

### 3.4 システム効果音・内蔵スピーカー抑止

- `routeSystemSounds == true` の場合、`DefaultSystemOutputDevice` をアクティブな外部ディスプレイへ切り替え、通知音・スクリーンショット音が本体スピーカーから鳴らないようにする。
- `DefaultOutputDevice` が内蔵スピーカー（`kAudioDeviceTransportTypeBuiltIn`）または割り当て済み外部ディスプレイのいずれかであり、かつアクティブ側と異なる場合は、**新しいアクティブ側の `engine.start` 成功後にのみ** `DefaultOutputDevice` をアクティブ側へ追従させる（起動前に切り替えて未起動・ハング中のデバイスへブラウザが接続し再生不能になるのを防ぐ）。
- アプリ終了時または `routeSystemSounds == false` 時は退避していた元のデバイスを復元する。

---

## 4. オーディオエンジン詳細仕様

### 4.1 入力キャプチャと出力分離構成

- macOS 27.3 では Process Tap と物理出力デバイスを同一 Aggregate Device に同居させると出力コールバックが駆動しないため、**Tap 専用プライベート Aggregate Device（入力側）** と **物理出力デバイス（出力側）** を `LockFreeRingBuffer` で分離する。
- 最大 32 スロット（`0`: 常設の Global Fallback Tap、自プロセス PID のみ除外 / `1...31`: 個別音量・ミュート設定済みアプリ用の個別 Tap。通知音等の短命プロセスで Global Tap を再生成しない）。
- 1 台 2ch ステレオ出力のため、全スロットの入力は `AudioDSP.routeAndMix(..., routing: .leftOnly, stereoWidth: 1.0, balance: balance)` により `mixCh0`（L）/ `mixCh1`（R）へ加算する。入力と出力のサンプルレートが異なる場合は線形補間リサンプリングを行う。
- 出力時は `targetScale` に対して 1-pole スムージング（係数 `0.002`、初期値 `0.0` からのフェードイン）を適用し、`AudioDSP.softLimit`（`tanh`）を通して出力バッファ（interleaved / non-interleaved 両対応）へ書き込む。
- 切替時の一瞬の音量スパイクや OS 素通り音漏れを防ぐため、`AudioDeviceStart` より前に新 `RenderEngineContext` へ現在の音量ゲインを適用し、さらに旧側を停止する前にミュート維持用の先行 Global Fallback Tap を張ってから旧出力を破棄する。

### 4.2 先行サンプルレートリセットと IO 停止検知・自動復旧

1. **先行サンプルレートリセット**
   - 別モニターへの切替時（`previousDeviceID != outputDevice.id`）および復旧リトライ時は、`AudioDeviceCreateIOProcID` / `AudioDeviceStart` の前に `resetSampleRateTimeline(deviceID:settleInterval:)`（48kHz ↔ 44.1kHz、先行時は各 0.12 秒＝計 0.24 秒で高速切替、失敗リトライ時は各 0.25 秒トグル）を先行実行し、DisplayPort Audio の 10 秒タイムアウト（`OSStatus = 1937010544`）を回避する。
2. **IO 停止（ゾンビ Tap）検知と復旧**
   - `outputRenderIOProc` 内で `callbackCount`（`Atomic<UInt64>`）をインクリメントする。
   - `AppCoordinator` の 66ms 監視ループで `audioEngine.isRunning && startingPairKey == nil` の間に約 2 秒（30 tick）以上 `callbackCount` が変化しない場合、まず `forcePreReset: true` で再起動を試みる。
   - 同一対象で再試行後も回復しない場合は、Process Tap による全アプリ無音状態（YouTube 等の再生停止）を防ぐため、エンジンを停止してバイパス状態（`isBypassed = true`）へ退避する。

---

## 5. データモデルと永続化仕様

保存先: `~/Library/Application Support/AudioCTRL/settings.json`（JSON, `prettyPrinted` / `sortedKeys`）。

| キー | 型 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `mode` | `OperationMode` | `.stereo` | `.stereo`（Manual）または `.windowFollow`（Follow） |
| `activeDisplaySide` | `DisplaySide` | `.left` | Manual モード時の出力先（`.left` / `.right`） |
| `leftDeviceUID` | `String?` | `nil` | 左ディスプレイ用 CoreAudio UID（起動時自動補完） |
| `rightDeviceUID` | `String?` | `nil` | 右ディスプレイ用 CoreAudio UID（起動時自動補完） |
| `swapDisplays` | `Bool` | `false` | 常に `false` へ正規化（UID 入替で左右交換） |
| `stereoWidth` | `Double` | `1.0` | ステレオ幅（`0.0...1.0`、単一出力モードでは予約項目・`1.0` 固定） |
| `balance` | `Double` | `0.0` | 左右バランス（`-1.0...1.0`） |
| `leftDelayMs` / `rightDelayMs` | `Double` | `0.0` | 遅延補正時間 [ms]（`0.0...50.0`、単一出力モードでは予約項目） |
| `masterVolume` / `leftVolume` / `rightVolume` | `Double` | `0.7` | 正規化音量（`0.0...1.0`） |
| `masterMuted` / `leftMuted` / `rightMuted` | `Bool` | `false` | ミュート状態 |
| `appOverrides` | `[String: AppRoutingOverride]` | `[:]` | アプリ別ルーティング上書き（単一出力モードでは予約項目） |
| `appVolumes` | `[String: Double]` | `[:]` | アプリ別音量（未指定時は `1.0`） |
| `appMuted` | `[String: Bool]` | `[:]` | アプリ別ミュート |
| `launchAtLogin` | `Bool` | `false` | ログイン時自動起動 |
| `routeSystemSounds` | `Bool` | `true` | システム効果音および内蔵スピーカーからの退避有効化 |

---

## 6. エラー処理・検証方法・進捗表

### 6.1 検証コマンド

- 単体テスト: `swift test --disable-sandbox -Xswiftc -warnings-as-errors`
- ビルド確認: `swift build --disable-sandbox -Xswiftc -warnings-as-errors`
- アプリバンドル作成・署名検証: `./scripts/build-app.sh && codesign --verify --deep --strict dist/AudioCTRL.app`

### 6.2 実装進捗表

| 項目 | 状態 | 根拠 |
| --- | --- | --- |
| B案（単一出力切替＋自動サンプルレート復旧）実装 | `done` | `DualDisplayAudioEngine.swift`, PR #8 |
| 高コントラスト Liquid Glass HUD・音量キー 1/4 ステップ | `done` | `VolumeHUDPanel.swift`, PR #9 |
| -36 dB 対数音量カーブ・左右同期＋UI個別音量・二重減衰解消 | `done` | `AudioDSP.swift`, `Models.swift`, `AudioCTRLViewModel.swift` |
| 片側未割り当て自動補完・IO停止検知自動復旧・既定出力追従 | `done` | `AppCoordinator.swift`, PR #12 |
| `Swap L ↔ R` 二重反転防止（`swapDisplays` 正規化） | `done` | `AppCoordinator.swift` |
| 本仕様書と実コードの並列デバッグ＆クロスレビュー | `done` | 3 領域独立レビュー完了・重大 4 件を修正 |
| `Apple Development` 固定署名・先行リセット・切替競合・バイパス UI 修正 | `done` | `build-app.sh`, `DualDisplayAudioEngine.swift`, `AppCoordinator.swift`, `MenuBarPopoverView.swift` |
| 32 段階音量刻み・スパイク防止・両側再生維持 UX・全体デバッグ重大修正 | `done` | `AppCoordinator.swift`, `DualDisplayAudioEngine.swift`, `AudioCTRLViewModel.swift` |
| ActiveApps 拡張・高コントラスト青トグル・UI/UX＆速度最適化 | `done` | `ProcessAudioMonitor.swift`, `MenuBarPopoverView.swift`, `SettingsView.swift`, `WindowDisplayTracker.swift`, `NowPlayingMonitor.swift` |
| 通知音GlobalTap安定化・VoiceIME保護・再生画面維持Follow・切替高速化 | `done` | `DualDisplayAudioEngine.swift`, `ProcessAudioMonitor.swift`, `AppCoordinator.swift` |
