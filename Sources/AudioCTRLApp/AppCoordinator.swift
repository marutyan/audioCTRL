import AppKit
import AudioCTRLCore
import CoreAudio
import Foundation

/// CoreAudio エンジン・ウィンドウ追跡・音量キー連動・UI 状態を統合制御する司令塔。
@MainActor
public final class AppCoordinator {
    /// UI パネルが現在表示中かどうか（非表示時はメーター UI 更新を間引く）。
    public var isPanelVisible = false
    /// UI バインディング用の ViewModel。
    public let viewModel: AudioCTRLViewModel

    private let settingsStore: AppSettingsStore
    private let deviceManager = AudioDeviceManager()
    private let processMonitor = ProcessAudioMonitor()
    private let audioEngine = DualDisplayAudioEngine()
    private let windowTracker = WindowDisplayTracker()
    private let nowPlayingMonitor = NowPlayingMonitor()
    private let mediaKeyInterceptor = MediaKeyInterceptor()
    private let hudController = VolumeHUDController()
    private let engineQueue = DispatchQueue(label: "com.audioctrl.engine-control", qos: .userInitiated)

    private var currentSessions: [AudioAppSession] = []
    private var currentDevices: [AudioOutputDevice] = []
    private var currentSnapshot = WindowTrackingSnapshot()
    private var currentNowPlaying: NowPlayingInfo?
    private var savedSystemOutputDeviceID: AudioDeviceID?
    private var savedDefaultOutputDeviceID: AudioDeviceID?
    private var activePairKey: String?
    private var startingPairKey: String?
    private var failedPairKey: String?
    private var lastAssignedPairKey: String?
    private var manualSideOverrideInFollow: DisplaySide?
    private var settingsGeneration: UInt64 = 0
    private var lastObservedCallbackCount: UInt64 = 0
    private var stalledTickCount: Int = 0
    private var recoveryAttemptedForKey: String?
    private var meterTask: Task<Void, Never>?
    private var testToneTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var wakeRecoveryTask: Task<Void, Never>?
    private var autoRetryTask: Task<Void, Never>?
    private var sleepObservers: [NSObjectProtocol] = []
    private var autoRetryCount: Int = 0
    private var isSystemSleeping = false
    private var accessibilityCheckTick: Int = 0
    private var hasStarted = false

    /// 音量キー1ステップあたりの増減幅（32段階、約 3.125% 刻み）。
    private static let volumeStep: Double = 1.0 / 32.0

    /// コーディネータを初期化する。
    public init(settingsStore: AppSettingsStore = AppSettingsStore()) {
        self.settingsStore = settingsStore
        self.viewModel = AudioCTRLViewModel(
            settings: AudioSettings(),
            isBypassed: true,
            bypassReason: "Initializing...",
            accessibilityGranted: PermissionsManager.isAccessibilityTrusted(),
            audioCaptureGranted: true
        )
        wireViewModelCallbacks()
    }

    /// 各種モニタ・エンジン・イベントタップの監視を開始する。
    public func start() {
        guard !hasStarted else { return }
        hasStarted = true

        Task { [weak self] in
            guard let self else { return }
            let loaded = (try? await settingsStore.load()) ?? AudioSettings()
            applyLoadedSettings(loaded)
            startSubsystems()
        }
    }

    /// 監視とオーディオエンジンを停止する。
    public func stop() {
        meterTask?.cancel()
        meterTask = nil
        testToneTask?.cancel()
        testToneTask = nil
        saveTask?.cancel()
        saveTask = nil
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil
        autoRetryTask?.cancel()
        autoRetryTask = nil
        for observer in sleepObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        sleepObservers.removeAll()
        if hasStarted {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(viewModel.settings) {
                let fileURL = AppSettingsStore.defaultFileURL()
                try? FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? data.write(to: fileURL, options: [.atomic])
            }
        }

        mediaKeyInterceptor.stop()
        nowPlayingMonitor.stop()
        windowTracker.stop()
        processMonitor.stopMonitoring()
        deviceManager.stopMonitoring()
        activePairKey = nil
        startingPairKey = nil
        let engine = audioEngine
        engineQueue.sync {
            engine.stop()
        }
        restoreSystemOutputDeviceIfNeeded()
        hasStarted = false
    }

    /// 音声出力中アプリ一覧を即時再取得して UI へ反映する。
    public func refreshActiveApps() {
        guard hasStarted else { return }
        handleSessionsChanged(processMonitor.refreshSessions())
    }

    // MARK: - Setup & Wiring

    private func applyLoadedSettings(_ settings: AudioSettings) {
        var updated = settings
        updated.launchAtLogin = PermissionsManager.isLaunchAtLoginEnabled
        // 画面座標の左右と音声デバイスの二重反転を防ぐため、swapDisplays は常に false に正規化する。
        updated.swapDisplays = false
        viewModel.settings = updated
        windowTracker.mode = updated.mode
        windowTracker.swapDisplays = false
        windowTracker.appOverrides = updated.appOverrides
        lastAssignedPairKey = pairKey(leftUID: updated.leftDeviceUID, rightUID: updated.rightDeviceUID)
    }

    private func startSubsystems() {
        // 1. 出力デバイスの監視
        deviceManager.onDevicesChanged = { [weak self] devices in
            Task { @MainActor [weak self] in
                self?.handleDevicesChanged(devices)
            }
        }
        deviceManager.startMonitoring()
        handleDevicesChanged(deviceManager.refreshDevices())

        // 2. 音声出力中プロセスの監視
        processMonitor.onSessionsChanged = { [weak self] sessions in
            Task { @MainActor [weak self] in
                self?.handleSessionsChanged(sessions)
            }
        }
        processMonitor.startMonitoring()
        handleSessionsChanged(processMonitor.refreshSessions())

        // 3. ウィンドウ位置・アクティブ側追跡
        windowTracker.onSnapshotChange = { [weak self] snapshot in
            self?.handleSnapshotChanged(snapshot)
        }
        windowTracker.start()
        handleSnapshotChanged(windowTracker.currentSnapshot)

        // 4. Now Playing（サムネイル・タイトル）監視
        nowPlayingMonitor.onNowPlayingChanged = { [weak self] info in
            self?.handleNowPlayingChanged(info)
        }
        nowPlayingMonitor.start()

        // 4.5. スリープ・画面スリープ時の事前停止と復帰時の自動復旧
        registerSleepObservers()

        // 5. キーボード音量キー横取り（未許可時は起動時に標準ポップアップで権限要求）
        if !PermissionsManager.isAccessibilityTrusted() {
            PermissionsManager.requestAccessibilityPermission()
        }
        mediaKeyInterceptor.onAction = { [weak self] action in
            Task { @MainActor [weak self] in
                self?.handleMediaKey(action)
            }
        }
        mediaKeyInterceptor.start()

        // 6. メーター更新ループ（約 15Hz）＆権限付与後の自動タップ復旧
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(66))
                guard let self else { break }
                if self.audioEngine.isRunning {
                    if self.isPanelVisible {
                        let levels = self.audioEngine.currentMeterLevels()
                        self.viewModel.leftMeterLevel = levels.left
                        self.viewModel.rightMeterLevel = levels.right
                    } else if self.viewModel.leftMeterLevel != 0 || self.viewModel.rightMeterLevel != 0 {
                        self.viewModel.leftMeterLevel = 0
                        self.viewModel.rightMeterLevel = 0
                    }

                    if self.startingPairKey == nil {
                        let count = self.audioEngine.outputCallbackCount()
                        if count != self.lastObservedCallbackCount {
                            self.lastObservedCallbackCount = count
                            self.stalledTickCount = 0
                            self.recoveryAttemptedForKey = nil
                        } else {
                            self.stalledTickCount += 1
                            // 約 2 秒間 IO コールバックが止まった場合はタイムライン復旧または安全停止＋自動リトライする
                            if self.stalledTickCount >= 30 {
                                self.stalledTickCount = 0
                                if let currentKey = self.activePairKey,
                                   self.recoveryAttemptedForKey != currentKey {
                                    self.recoveryAttemptedForKey = currentKey
                                    self.activePairKey = nil
                                    self.failedPairKey = nil
                                    self.evaluateEngineAndRouting(forcePreReset: true)
                                } else {
                                    self.failedPairKey = self.activePairKey
                                    self.stopEngineAsync()
                                    self.viewModel.isBypassed = true
                                    self.viewModel.bypassReason = "Display audio stalled. Reconnecting automatically..."
                                    self.mediaKeyInterceptor.isBypassed = true
                                    self.scheduleAutoRetry()
                                }
                            }
                        }
                    }
                } else {
                    if self.viewModel.leftMeterLevel != 0 || self.viewModel.rightMeterLevel != 0 {
                        self.viewModel.leftMeterLevel = 0
                        self.viewModel.rightMeterLevel = 0
                    }
                    self.stalledTickCount = 0
                    self.lastObservedCallbackCount = 0
                }
                self.accessibilityCheckTick &+= 1
                let checkInterval = self.viewModel.accessibilityGranted ? 75 : 15
                if self.accessibilityCheckTick % checkInterval == 0 {
                    let trusted = PermissionsManager.isAccessibilityTrusted()
                    self.viewModel.accessibilityGranted = trusted
                    if trusted && !self.mediaKeyInterceptor.isRunning {
                        self.mediaKeyInterceptor.start()
                    }
                }
            }
        }
    }

    private func wireViewModelCallbacks() {
        viewModel.onSettingsChanged = { [weak self] newSettings in
            self?.handleSettingsChanged(newSettings)
        }

        viewModel.onAudioParametersChanged = { [weak self] newSettings in
            self?.handleAudioParametersChanged(newSettings)
        }

        viewModel.onTestToneRequested = { [weak self] side in
            self?.playTestTone(for: side)
        }

        viewModel.onSwapDisplaysRequested = { [weak self] in
            guard let self else { return }
            self.failedPairKey = nil
            self.viewModel.testToneError = nil
            var next = self.viewModel.settings
            let oldLeft = next.leftDeviceUID
            next.leftDeviceUID = next.rightDeviceUID
            next.rightDeviceUID = oldLeft
            // 画面座標の左右は固定のまま、割り当てられた音声出力デバイスのみを入れ替える。
            next.swapDisplays = false
            self.viewModel.settings = next
            self.viewModel.justSwapped = true
            self.handleSettingsChanged(next)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1200))
                self?.viewModel.justSwapped = false
            }
        }

        viewModel.onRefreshDevicesRequested = { [weak self] in
            guard let self else { return }
            self.resetAutoRetry()
            self.failedPairKey = nil
            self.recoveryAttemptedForKey = nil
            self.viewModel.testToneError = nil
            self.handleDevicesChanged(self.deviceManager.refreshDevices())
        }

        viewModel.onRequestAccessibilityPermission = {
            PermissionsManager.requestAccessibilityPermission()
            PermissionsManager.openAccessibilitySettings()
        }

        viewModel.onSelectActiveSide = { [weak self] side in
            guard let self else { return }
            self.resetAutoRetry()
            self.manualSideOverrideInFollow = side
            self.failedPairKey = nil
            self.evaluateEngineAndRouting()
            self.scheduleSave(self.viewModel.settings)
        }

        viewModel.onOpenAccessibilitySettings = {
            if !PermissionsManager.isAccessibilityTrusted() {
                PermissionsManager.requestAccessibilityPermission()
            }
            PermissionsManager.openAccessibilitySettings()
        }

        viewModel.onOpenAudioCaptureSettings = {
            PermissionsManager.openAudioCaptureSettings()
        }

        viewModel.onToggleLaunchAtLogin = { [weak self] enabled in
            guard let self else { return }
            do {
                try PermissionsManager.setLaunchAtLogin(enabled)
                var next = self.viewModel.settings
                next.launchAtLogin = PermissionsManager.isLaunchAtLoginEnabled
                self.viewModel.settings = next
                self.scheduleSave(next)
            } catch {
                // 登録失敗時は実状態へ戻す
                var next = self.viewModel.settings
                next.launchAtLogin = PermissionsManager.isLaunchAtLoginEnabled
                self.viewModel.settings = next
            }
        }

        viewModel.onQuitRequested = { [weak self] in
            self?.stop()
            NSApplication.shared.terminate(nil)
        }
    }

    // MARK: - Event Handlers

    private func nextSettingsGeneration() -> UInt64 {
        settingsGeneration &+= 1
        return settingsGeneration
    }

    private func handleAudioParametersChanged(_ newSettings: AudioSettings) {
        audioEngine.updateGlobalParametersOnly(newSettings, generation: nextSettingsGeneration())
        scheduleSave(newSettings)
    }

    private func handleSettingsChanged(_ newSettings: AudioSettings) {
        let newPairKey = pairKey(leftUID: newSettings.leftDeviceUID, rightUID: newSettings.rightDeviceUID)
        if newPairKey != lastAssignedPairKey {
            lastAssignedPairKey = newPairKey
            failedPairKey = nil
        }
        if newSettings.mode == .stereo {
            manualSideOverrideInFollow = nil
        }
        windowTracker.mode = newSettings.mode
        windowTracker.swapDisplays = newSettings.swapDisplays
        windowTracker.appOverrides = newSettings.appOverrides

        evaluateEngineAndRouting()
        scheduleSave(newSettings)
    }

    private func handleDevicesChanged(_ devices: [AudioOutputDevice]) {
        if devices != currentDevices {
            resetAutoRetry()
            failedPairKey = nil
            recoveryAttemptedForKey = nil
        }
        currentDevices = devices
        viewModel.availableDevices = Self.disambiguatedDeviceItems(from: devices)

        // 未割り当てまたは未接続 UID の側があれば、内蔵スピーカー以外の2ch以上出力デバイスを自動補完する
        var settings = viewModel.settings
        let connectedUIDs = Set(devices.map(\.uid))
        let externalCandidates = devices.filter {
            $0.transportType != kAudioDeviceTransportTypeBuiltIn && !$0.isBluetooth && $0.channelCount >= 2
        }
        .sorted { $0.uid < $1.uid }

        var settingsUpdated = false
        let leftValid = settings.leftDeviceUID.map { connectedUIDs.contains($0) } ?? false
        let rightValid = settings.rightDeviceUID.map { connectedUIDs.contains($0) } ?? false

        if !leftValid, let candidate = externalCandidates.first(where: { $0.uid != settings.rightDeviceUID }) {
            settings.leftDeviceUID = candidate.uid
            settingsUpdated = true
        }
        if !rightValid, let candidate = externalCandidates.first(where: { $0.uid != settings.leftDeviceUID }) {
            settings.rightDeviceUID = candidate.uid
            settingsUpdated = true
        }
        if settingsUpdated {
            viewModel.settings = settings
            scheduleSave(settings)
        }

        evaluateEngineAndRouting()
    }

    private func handleSessionsChanged(_ sessions: [AudioAppSession]) {
        let previousSides = playingDisplaySides()
        currentSessions = sessions
        let nextSides = playingDisplaySides()
        if viewModel.settings.mode == .windowFollow,
           previousSides != nextSides,
           nextSides.hasLeft != nextSides.hasRight {
            manualSideOverrideInFollow = nil
            evaluateEngineAndRouting()
        } else {
            syncEngineAndViewModelApps()
        }
    }

    private func handleSnapshotChanged(_ snapshot: WindowTrackingSnapshot) {
        let previousSides = playingDisplaySides()
        currentSnapshot = snapshot
        viewModel.activeVolumeTarget = snapshot.volumeTarget
        let nextSides = playingDisplaySides()
        if viewModel.settings.mode == .windowFollow,
           previousSides != nextSides,
           nextSides.hasLeft != nextSides.hasRight {
            manualSideOverrideInFollow = nil
            evaluateEngineAndRouting()
        } else {
            syncEngineAndViewModelApps()
        }
    }

    /// 左右どちらのディスプレイに再生中アプリが存在するかを返す。
    private func playingDisplaySides() -> (hasLeft: Bool, hasRight: Bool) {
        var hasLeft = false
        var hasRight = false
        for session in currentSessions where session.isPlaying {
            if let sides = currentSnapshot.appWindowSides[session.parentPID] {
                if sides.contains(.left) { hasLeft = true }
                if sides.contains(.right) { hasRight = true }
            } else {
                switch currentSnapshot.appRoutings[session.parentPID] {
                case .leftOnly:
                    hasLeft = true
                case .rightOnly:
                    hasRight = true
                case .stereo, .none:
                    break
                }
            }
            if hasLeft && hasRight {
                break
            }
        }
        return (hasLeft, hasRight)
    }

    private func handleNowPlayingChanged(_ info: NowPlayingInfo?) {
        currentNowPlaying = info
        syncEngineAndViewModelApps()
    }

    /// 接続中の Bluetooth オーディオ出力デバイスのうち優先すべきものを返す（既定出力を優先）。
    private func preferredBluetoothOutputDevice() -> AudioOutputDevice? {
        let bluetoothDevices = currentDevices.filter(\.isBluetooth)
        guard !bluetoothDevices.isEmpty else { return nil }
        if let defaultID = deviceManager.getDefaultOutputDeviceID(),
           let currentDefault = bluetoothDevices.first(where: { $0.id == defaultID }) {
            return currentDefault
        }
        return bluetoothDevices.first
    }

    private func evaluateEngineAndRouting(forcePreReset: Bool = false) {
        if isSystemSleeping {
            return
        }
        let settings = viewModel.settings

        // Bluetooth オーディオ出力デバイス（イヤホン等）が接続されている間はバイパスし、OS の既定出力を Bluetooth へ任せる。
        if let bluetoothDevice = preferredBluetoothOutputDevice() {
            stopEngineAsync()
            if deviceManager.getDefaultOutputDeviceID() != bluetoothDevice.id {
                _ = deviceManager.setDefaultOutputDevice(deviceID: bluetoothDevice.id)
            }
            if settings.routeSystemSounds,
               deviceManager.getDefaultSystemOutputDeviceID() != bluetoothDevice.id {
                _ = deviceManager.setDefaultSystemOutputDevice(deviceID: bluetoothDevice.id)
            }
            viewModel.isBypassed = true
            viewModel.bypassReason = "Bluetooth output active (\(bluetoothDevice.name))."
            mediaKeyInterceptor.isBypassed = true
            syncEngineAndViewModelApps()
            return
        }

        let pair = deviceManager.resolveDevices(
            leftUID: settings.leftDeviceUID,
            rightUID: settings.rightDeviceUID
        )

        // 選択中の側（Manual は activeDisplaySide、Follow は UI 手動指定・再生中プロセスがある画面を維持/追従）に対応する出力デバイスを決定する
        let desiredSide: DisplaySide = switch settings.mode {
        case .stereo:
            settings.activeDisplaySide
        case .windowFollow:
            if let override = manualSideOverrideInFollow {
                override
            } else {
                switch playingDisplaySides() {
                case (true, false): .left
                case (false, true): .right
                case (true, true), (false, false): viewModel.activeOutputSide
                }
            }
        }

        let selectedTarget: (side: DisplaySide, device: AudioOutputDevice)? = {
            if desiredSide == .left, let left = pair.left {
                return (.left, left)
            }
            if desiredSide == .right, let right = pair.right {
                return (.right, right)
            }
            if let left = pair.left {
                return (.left, left)
            }
            if let right = pair.right {
                return (.right, right)
            }
            return nil
        }()

        guard let target = selectedTarget else {
            stopEngineAsync()
            syncSystemAndDefaultOutputDevices(preferredDeviceID: nil)
            viewModel.isBypassed = true
            if settings.leftDeviceUID == nil && settings.rightDeviceUID == nil {
                viewModel.bypassReason = "Assign Left or Right display output in Settings."
            } else {
                viewModel.bypassReason = "Waiting for assigned display to connect."
            }
            mediaKeyInterceptor.isBypassed = true
            syncEngineAndViewModelApps()
            return
        }

        viewModel.activeOutputSide = target.side
        let targetKey = "\(target.side.rawValue)|\(target.device.uid)|\(target.device.id)"

        // 既に同じデバイスで起動済みなら出力側とシステム効果音設定のみ同期する
        if activePairKey == targetKey && audioEngine.isRunning {
            viewModel.isBypassed = false
            viewModel.bypassReason = nil
            mediaKeyInterceptor.isBypassed = false
            syncSystemAndDefaultOutputDevices(preferredDeviceID: target.device.id)
            syncEngineAndViewModelApps()
            return
        }

        // 同じデバイスで既に失敗済みの場合は無限リトライせずバイパス表示を維持する
        if failedPairKey == targetKey {
            viewModel.isBypassed = true
            viewModel.bypassReason = "Display output did not respond. Check monitor power/connection, then click Retry."
            mediaKeyInterceptor.isBypassed = true
            syncEngineAndViewModelApps()
            return
        }

        // 既に同じデバイスを起動中なら完了を待つ
        if startingPairKey == targetKey {
            syncEngineAndViewModelApps()
            return
        }

        // 出力先デバイスが変わった場合はバックグラウンドキューで旧側停止→新側起動（＋必要時サンプルレート復旧）を実行する
        startingPairKey = targetKey
        activePairKey = nil
        stalledTickCount = 0
        lastObservedCallbackCount = 0
        viewModel.isBypassed = true
        viewModel.bypassReason = "Switching to \(target.side == .left ? "Left" : "Right") display..."
        mediaKeyInterceptor.isBypassed = true

        let engine = audioEngine
        let targetDevice = target.device
        let targetSide = target.side
        engineQueue.async { [weak self] in
            do {
                try engine.start(outputDevice: targetDevice, side: targetSide, preResetTimeline: forcePreReset)
                Task { @MainActor [weak self] in
                    guard let self, self.startingPairKey == targetKey else {
                        return
                    }
                    self.startingPairKey = nil
                    self.activePairKey = targetKey
                    self.failedPairKey = nil
                    self.lastObservedCallbackCount = self.audioEngine.outputCallbackCount()
                    self.stalledTickCount = 0
                    self.resetAutoRetry()
                    self.viewModel.isBypassed = false
                    self.viewModel.bypassReason = nil
                    self.mediaKeyInterceptor.isBypassed = false
                    self.syncSystemAndDefaultOutputDevices(preferredDeviceID: targetDevice.id)
                    self.syncEngineAndViewModelApps()
                }
            } catch {
                engine.stop()
                Task { @MainActor [weak self] in
                    guard let self, self.startingPairKey == targetKey else { return }
                    self.startingPairKey = nil
                    self.activePairKey = nil
                    self.failedPairKey = targetKey
                    self.viewModel.isBypassed = true
                    self.viewModel.bypassReason = "Display output did not respond. Check monitor power/connection, then click Retry."
                    self.mediaKeyInterceptor.isBypassed = true
                    self.scheduleAutoRetry()
                    self.syncEngineAndViewModelApps()
                }
            }
        }

        syncEngineAndViewModelApps()
    }

    private func registerSleepObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let sleepNames: [NSNotification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification
        ]
        for name in sleepNames {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isSystemSleeping = true
                    self.wakeRecoveryTask?.cancel()
                    self.resetAutoRetry()
                    self.stopEngineAsync()
                }
            }
            sleepObservers.append(token)
        }

        let wakeNames: [NSNotification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification
        ]
        for name in wakeNames {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isSystemSleeping = false
                    self.wakeRecoveryTask?.cancel()
                    self.wakeRecoveryTask = Task { @MainActor [weak self] in
                        // DisplayPort Audio のリンク再ネゴシエーション完了を待ってから再構築する
                        try? await Task.sleep(for: .seconds(1))
                        guard !Task.isCancelled, let self, !self.isSystemSleeping else { return }
                        self.failedPairKey = nil
                        self.recoveryAttemptedForKey = nil
                        self.resetAutoRetry()
                        self.handleDevicesChanged(self.deviceManager.refreshDevices())
                        self.evaluateEngineAndRouting(forcePreReset: true)
                    }
                }
            }
            sleepObservers.append(token)
        }
    }

    private func resetAutoRetry() {
        autoRetryTask?.cancel()
        autoRetryTask = nil
        autoRetryCount = 0
    }

    private func scheduleAutoRetry() {
        let delays = [3, 8, 20]
        guard autoRetryCount < delays.count else { return }
        let delaySeconds = delays[autoRetryCount]
        autoRetryCount += 1
        autoRetryTask?.cancel()
        autoRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self, !self.isSystemSleeping else { return }
            self.failedPairKey = nil
            self.recoveryAttemptedForKey = nil
            self.handleDevicesChanged(self.deviceManager.refreshDevices())
            self.evaluateEngineAndRouting(forcePreReset: true)
        }
    }

    private func stopEngineAsync() {
        activePairKey = nil
        startingPairKey = nil
        let engine = audioEngine
        engineQueue.async {
            engine.stop()
        }
    }

    private func pairKey(leftUID: String?, rightUID: String?) -> String? {
        guard let leftUID, let rightUID else { return nil }
        return "\(leftUID)|\(rightUID)"
    }

    /// 通知音・スクショ音および内蔵スピーカー向け既定出力を外部ディスプレイへ退避し、無効化時は元へ戻す。
    private func syncSystemAndDefaultOutputDevices(preferredDeviceID: AudioDeviceID?) {
        let externalFallbackID = currentDevices.first(where: {
            $0.transportType != kAudioDeviceTransportTypeBuiltIn && !$0.isBluetooth && $0.channelCount >= 2
        })?.id
        let targetExternalID = preferredDeviceID ?? externalFallbackID

        guard viewModel.settings.routeSystemSounds, let targetExternalID else {
            restoreSystemOutputDeviceIfNeeded()
            return
        }

        if savedSystemOutputDeviceID == nil {
            savedSystemOutputDeviceID = deviceManager.getDefaultSystemOutputDeviceID()
        }
        if deviceManager.getDefaultSystemOutputDeviceID() != targetExternalID {
            _ = deviceManager.setDefaultSystemOutputDevice(deviceID: targetExternalID)
        }

        if let currentDefaultID = deviceManager.getDefaultOutputDeviceID(),
           let currentDefault = currentDevices.first(where: { $0.id == currentDefaultID }) {
            let assignedUIDs = Set([viewModel.settings.leftDeviceUID, viewModel.settings.rightDeviceUID].compactMap { $0 })
            if currentDefault.transportType == kAudioDeviceTransportTypeBuiltIn {
                if savedDefaultOutputDeviceID == nil {
                    savedDefaultOutputDeviceID = currentDefaultID
                }
                _ = deviceManager.setDefaultOutputDevice(deviceID: targetExternalID)
            } else if assignedUIDs.contains(currentDefault.uid), currentDefaultID != targetExternalID {
                _ = deviceManager.setDefaultOutputDevice(deviceID: targetExternalID)
            }
        }
    }

    /// 退避していた元のシステム効果音出力デバイスおよび既定出力デバイスを復元する。
    private func restoreSystemOutputDeviceIfNeeded() {
        if let savedID = savedSystemOutputDeviceID {
            savedSystemOutputDeviceID = nil
            _ = deviceManager.setDefaultSystemOutputDevice(deviceID: savedID)
        }
        if let savedDefaultID = savedDefaultOutputDeviceID {
            savedDefaultOutputDeviceID = nil
            _ = deviceManager.setDefaultOutputDevice(deviceID: savedDefaultID)
        }
    }

    private func syncEngineAndViewModelApps() {
        let settings = viewModel.settings
        var routingsBySessionID: [String: ResolvedRouting] = [:]
        var appItems: [ActiveAppItem] = []

        for session in currentSessions {
            let override = settings.appOverrides[session.id] ?? .auto
            let resolved: ResolvedRouting

            if settings.mode == .stereo {
                // ステレオモード時は手動上書きが .left/.right 指定でない限り .stereo
                switch override {
                case .left: resolved = .leftOnly
                case .right: resolved = .rightOnly
                case .auto, .both: resolved = .stereo
                }
            } else {
                // 画面連動モード時はまず手動上書きを確認し、.auto ならウィンドウ追跡結果を使う
                switch override {
                case .left:
                    resolved = .leftOnly
                case .right:
                    resolved = .rightOnly
                case .both:
                    resolved = .stereo
                case .auto:
                    resolved = currentSnapshot.appRoutings[session.parentPID] ?? .stereo
                }
            }

            routingsBySessionID[session.id] = resolved

            let estimatedSide: DisplaySide? = switch resolved {
            case .leftOnly: .left
            case .rightOnly: .right
            case .stereo: nil
            }

            let matchedNowPlaying = matchingNowPlaying(for: session)

            appItems.append(
                ActiveAppItem(
                    id: session.id,
                    name: session.displayName,
                    icon: session.icon,
                    estimatedSide: estimatedSide,
                    override: override,
                    resolvedRouting: resolved,
                    volume: settings.appVolumes[session.id] ?? 1.0,
                    isMuted: settings.appMuted[session.id] ?? false,
                    isPlaying: session.isPlaying,
                    mediaTitle: matchedNowPlaying?.title,
                    mediaSubtitle: matchedNowPlaying?.artist,
                    artwork: matchedNowPlaying?.artwork
                )
            )
        }

        viewModel.activeApps = appItems

        let engine = audioEngine
        let generation = nextSettingsGeneration()
        let sessionsSnapshot = currentSessions
        let routingsSnapshot = routingsBySessionID
        engineQueue.async {
            engine.updateState(
                settings: settings,
                generation: generation,
                sessions: sessionsSnapshot,
                appRoutings: routingsSnapshot
            )
        }
    }

    /// セッションに対応する Now Playing 情報を照合して返す。
    private func matchingNowPlaying(for session: AudioAppSession) -> NowPlayingInfo? {
        guard let info = currentNowPlaying else { return nil }
        if let infoBundle = info.bundleID, let sessionBundle = session.bundleID {
            if infoBundle.caseInsensitiveCompare(sessionBundle) == .orderedSame {
                return info
            }
        }
        if info.bundleID == nil && session.isPlaying && currentSessions.filter(\.isPlaying).count == 1 && info.isPlaying {
            return info
        }
        return nil
    }

    // MARK: - Media Key & Test Tone

    private func handleMediaKey(_ action: MediaKeyAction) {
        var next = viewModel.settings
        let hudTarget: VolumeTarget = viewModel.activeOutputSide == .left ? .leftDisplay : .rightDisplay
        let baseVolume = viewModel.activeOutputSide == .left ? next.leftVolume : next.rightVolume

        switch action {
        case .volumeUp(let fine):
            let step = fine ? (Self.volumeStep / 4.0) : Self.volumeStep
            let nextVolume = ((baseVolume + step) / step).rounded() * step
            next.setSynchronizedVolume(nextVolume)
            next.masterMuted = false
        case .volumeDown(let fine):
            let step = fine ? (Self.volumeStep / 4.0) : Self.volumeStep
            let nextVolume = ((baseVolume - step) / step).rounded() * step
            next.setSynchronizedVolume(nextVolume)
        case .muteToggle:
            next.masterMuted.toggle()
        }

        viewModel.settings = next
        handleSettingsChanged(next)
        hudController.show(target: hudTarget, volume: next.masterVolume, isMuted: next.masterMuted)
    }

    private func playTestTone(for side: DisplaySide) {
        let uid = side == .left ? viewModel.settings.leftDeviceUID : viewModel.settings.rightDeviceUID
        guard let uid, let device = currentDevices.first(where: { $0.uid == uid }) else {
            return
        }

        testToneTask?.cancel()
        viewModel.testingSide = side
        viewModel.testToneError = nil

        let frequency: Double = side == .left ? 440.0 : 523.25
        testToneTask = Task { [weak self] in
            guard let self else { return }
            let succeeded = await self.deviceManager.playTestTone(deviceID: device.id, frequency: frequency)
            if !Task.isCancelled {
                self.viewModel.testingSide = nil
                if !succeeded {
                    let sideLabel = side == .left ? "Left" : "Right"
                    self.viewModel.testToneError = "\(sideLabel) display did not respond to audio."
                }
            }
        }
    }

    /// 同名デバイスが複数ある場合、UID 順で `#1`, `#2` を付与した UI 表示用アイテム一覧を返す。
    private static func disambiguatedDeviceItems(from devices: [AudioOutputDevice]) -> [AudioOutputDeviceItem] {
        let grouped = Dictionary(grouping: devices, by: { $0.name })
        var suffixByUID: [String: String] = [:]
        for (name, group) in grouped where group.count > 1 {
            let sorted = group.sorted { $0.uid < $1.uid }
            for (index, dev) in sorted.enumerated() {
                suffixByUID[dev.uid] = "\(name) #\(index + 1)"
            }
        }
        return devices.map { device in
            AudioOutputDeviceItem(
                id: device.uid,
                name: suffixByUID[device.uid] ?? device.name,
                channelCount: device.channelCount
            )
        }
    }

    private func scheduleSave(_ settings: AudioSettings) {
        saveTask?.cancel()
        saveTask = Task { [settingsStore] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            try? await settingsStore.save(settings)
        }
    }
}
