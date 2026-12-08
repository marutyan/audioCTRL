# Dell S2725QC × 2（USB-C 直挿し）同時オーディオ出力 実験報告書

## 1. 実験の目的と結論

MacBook Pro 本体のスピーカー故障に伴い、USB-C（Thunderbolt）で1本ずつ直挿し接続した同一型番モニター **Dell S2725QC × 2台** を、左右独立のステレオスピーカーとして同時駆動できるかを CoreAudio レベルで切り分け検証した。

**結論（判定: パターン 2 — 同時ストリーム不可）**
- Dell S2725QC の 2 台は、**それぞれ単体では正常に音声を出力できる**（ハードウェア故障ではない）。
- しかし、**USB-C（DisplayPort Audio）で 2 台を同時に接続した環境では、同時に 1 台のオーディオストリームしか有効化できない**。片方をサンプルレート切り替え等で復帰させると、もう片方が 10 秒タイムアウト（`OSStatus = 1937010544 / 'stop'`）で停止するシーソー現象が発生した。
- この制約は Aggregate Device の有無や起動順序（A→B / B→A）に依存せず発生するため、**USB-C 2 本接続のまま 2 台同時ステレオ出力を行うことは macOS 27.3 / Apple Silicon DisplayPort Audio ドライバの仕様・制約上、不可能**と確定した。

---

## 2. 検証環境

- **ホスト**: Apple Silicon MacBook Pro（macOS 27.3 / Build 26C60）
- **外部モニター**: Dell S2725QC × 2 台（ともに `6016×3384 @ 120Hz`、USB-C ケーブルで本体へ1本ずつ直挿し）
- **CoreAudio 上の認識**:
  - Device A: `name="DELL S2725QC"`, `uid="10AC72A2-0000-0000-1F24-0104B53C2278"`, `48000.0 Hz / 2ch`
  - Device B: `name="DELL S2725QC"`, `uid="10AC72A2-0000-0000-1F24-0104B53C2278_00000000"`, `48000.0 Hz / 2ch`
  - 両デバイスは同じ `clockDomain=1835100526` を共有。

---

## 3. 実験一覧と実測値

### 実験 1: Process Tap ＋ 単一非公開 Aggregate Device（方式A PoC）
- **構成**: 自プロセス除外 Global Tap と左右モニター SubDevice を 1 つの Private Aggregate Device に統合し、単一 IOProc で処理。
- **実測値**:
  - `AudioHardwareCreateProcessTap` / `AudioHardwareCreateAggregateDevice` / `AudioDeviceStart`: いずれも `0 (noErr)`（`Input ch=[2]`, `Output ch=[2, 2]`）
  - しかし **`callbacks = 0`**（IOProc コールバックが一度も発火しない）。
- **追加切り分け**（`BuiltInSpeakerDevice` を用いた比較）:
  - `TapOnly`（Tap のみの Aggregate）: `start=0`, `callbacks=34`（0.4秒間）
  - `BuiltInNoTap`（出力のみの Aggregate）: `start=0`, `callbacks=35`（0.4秒間）
  - `BuiltInWithTap`（SubDevice と Tap を同居）: `start=0`, **`callbacks=0`**
- **知見**: macOS 27.3 では、SubDevice と Process Tap を同じ Aggregate Device に入れると IOProc が呼ばれない。入力 Tap と出力は別デバイスに分けてリングバッファで中継する必要がある。

### 実験 2: 出力専用 Aggregate Device（`DualDellNoTap`）
- **構成**: Tap を外し、Dell 2 台のみを 1 つの 4ch 出力用 Private Aggregate Device（左: Drift 0、右: Drift 1）として起動。
- **実測値**:
  - `AudioHardwareCreateAggregateDevice`: `0 (noErr)`
  - `AudioDeviceStart`: **`1937010544 ('stop')`**（所要時間 `10.079s`）、`callbacks = 0`

### 実験 3: Aggregate Device 不使用・独立同時出力（`DualDellIndependent`）
- **構成**: Aggregate Device を一切使わず、Device A（440Hz）と Device B（660Hz）へ個別に `AudioDeviceCreateIOProcID` を登録し、起動順を変えて同時起動を試行。
- **実測値（ケーブル再接続前・初回）**:
  - **A → B 順**:
    - Device A (`ID=48`): `start = 0 (noErr)`, `0.223s`, `callbacks = 1322`
    - Device B (`ID=98`): `start = 1937010544 ('stop')`, `10.086s`, `callbacks = 0`
  - **B → A 順**:
    - Device B (`ID=98`): `start = 1937010544 ('stop')`, `10.094s`, `callbacks = 0`
    - Device A (`ID=48`): `start = 0 (noErr)`, `0.033s`, `callbacks = 377`

### 実験 4: サンプルレートトグルによる Device B 単体復旧（`SingleDellB`）＋ 同時出力再検証
- **操作**: Device B（`ID=98`）に対して `kAudioDevicePropertyNominalSampleRate` を `48000.0 → 44100.0 → 48000.0` へトグルし、Device A に触れず単体起動。
- **Step 2（Device B 単体）実測値**:
  - SampleRate トグル: `48000->44100 (0)`, `44100->48000 (0)`
  - Device B (`ID=98`, 660Hz) 単体 `AudioDeviceStart`: **`0 (noErr)`**、所要時間 **`0.234s`**、`callbacks = 283`（3秒間）
- **Step 3（そのまま `DualDellIndependent` 再実行）実測値**:
  - **A → B 順**:
    - Device A (`ID=48`): **`1937010544 ('stop')`**, `10.087s`, `callbacks = 0`
    - Device B (`ID=98`): **`0 (noErr)`**, `0.163s`, `callbacks = 283`
  - **B → A 順**:
    - Device B (`ID=98`): **`0 (noErr)`**, `0.207s`, `callbacks = 1228`
    - Device A (`ID=48`): **`1937010544 ('stop')`**, `10.084s`, `callbacks = 0`
- **知見**: サンプルレートトグルによって Device B が有効になった瞬間、それまで正常だった Device A が `'stop'` 状態へ切り替わった。つまり、**2台の Dell モニターは単体ではどちらも正常に鳴るが、DisplayPort Audio（USB-C）経路では同時に1台しかストリームを開けない**ことが実証された。

---

## 4. 今後の選択肢

| 案 | 内容 | 実現できる機能 | 必要な変更 |
|---|---|---|---|
| **A案: 片方を HDMI 接続へ変更** | 左モニター＝HDMI、右モニター＝USB-C 等で音声経路を分離し、2台同時起動が通るか検証する | **2台同時ステレオ出力** ＋ **画面連動の同時分離再生（左＝通話 / 右＝YouTube）** | ケーブル1本を HDMI へ変更（通れば既存設計を活かせる） |
| **B案: USB-C 2本のまま 1台切替駆動** | アクティブ／選択中のモニター側へ 1 台だけ出力を自動切り替えする | **USB-C 2本のまま利用可能**、ウィンドウ位置連動の自動切替、音量キー連動、プロセス別音量、通知音抑止 | 同時ステレオ／2台同時別音声は不可。切替時に必要ならサンプルレートリセットを自動実行 |
