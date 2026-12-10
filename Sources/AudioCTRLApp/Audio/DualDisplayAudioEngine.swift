import AudioCTRLCore
import CoreAudio
import Foundation
import Synchronization
import os

/// `DualDisplayAudioEngine` で発生する CoreAudio 構築・開始エラー。
public enum DualDisplayAudioEngineError: Error, LocalizedError, Sendable {
    case invalidDevices
    case aggregateDeviceCreationFailed(OSStatus)
    case processTapCreationFailed(OSStatus)
    case tapUIDUnavailable(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case deviceStartFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidDevices:
            return "左右の異なる出力デバイスが揃っていません。"
        case .aggregateDeviceCreationFailed(let status):
            return "Aggregate Device の作成に失敗しました (OSStatus: \(status))。"
        case .processTapCreationFailed(let status):
            return "Process Tap の作成に失敗しました (OSStatus: \(status))。"
        case .tapUIDUnavailable(let status):
            return "Tap UID の取得に失敗しました (OSStatus: \(status))。"
        case .ioProcCreationFailed(let status):
            return "IOProc の登録に失敗しました (OSStatus: \(status))。"
        case .deviceStartFailed(let status):
            return "オーディオデバイスの開始に失敗しました (OSStatus: \(status))。"
        }
    }
}

/// 左右ディスプレイを 4ch Private Aggregate Device として駆動し、アプリ別 Process Tap をミキシングするエンジン。
public final class DualDisplayAudioEngine: @unchecked Sendable {
    /// 同時管理可能な Tap スロットの最大数（スロット 0 は Global Tap、1..<maxSlots は個別アプリ Tap）。
    private static let maxSlots = 32
    /// グローバルフォールバック Tap 用の固定スロット番号。
    private static let globalSlotIndex = 0
    /// 1 IO サイクルで処理する最大フレームチャンク数。
    private static let maxFrameChunk = 4096
    /// Global Fallback Tap のミュートや IO 干渉から常に除外する外部アプリのバンドル ID。
    private static let tapExcludedBundleIDs: Set<String> = [
        "com.voiceime.app",
    ]

    private struct TapHandle {
        let tapID: AudioObjectID
        let tapUID: String
        let aggregateDeviceID: AudioDeviceID
        let ioProcID: AudioDeviceIOProcID
        let inputContext: TapInputContext
        let slotIndex: Int
        let processObjectIDs: [AudioObjectID]
    }

    private struct EngineState {
        var isRunning = false
        var outputDevice: AudioOutputDevice?
        var outputSide: DisplaySide = .left
        var outputDeviceID: AudioDeviceID = kAudioObjectUnknown
        var lastDrivenDeviceID: AudioDeviceID = kAudioObjectUnknown
        var outputIOProcID: AudioDeviceIOProcID?
        var renderContext: RenderEngineContext?
        var appTaps: [String: TapHandle] = [:]
        var globalTap: TapHandle?
        var lastExcludedPIDObjects: [AudioObjectID] = []
        var settingsGeneration: UInt64 = 0
        var lastSettings = AudioSettings()
        var lastSessions: [AudioAppSession] = []
        var lastRoutings: [String: ResolvedRouting] = [:]
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: EngineState())
    private let lifecycleLock = NSLock()
    private let meterPair = AtomicMeterPair()
    private let selfPID = ProcessInfo.processInfo.processIdentifier

    /// エンジンが現在動作中かどうか。
    public var isRunning: Bool {
        stateLock.withLock { $0.isRunning }
    }

    /// エンジンを初期化する。
    public init() {}

    deinit {
        stop()
    }

    /// 指定された単一ディスプレイデバイスに対して Process Tap ミキシング出力を開始する。
    /// 切替時にDisplayPort Audioのタイムライン詰まり(`'stop'`)が発生した場合はサンプルレートトグルで自動復旧を試みる。
    public func start(
        outputDevice: AudioOutputDevice,
        side: DisplaySide,
        preResetTimeline: Bool = false
    ) throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        let alreadySameRunning = stateLock.withLock { state -> Bool in
            guard !preResetTimeline,
                  state.isRunning,
                  state.outputDevice?.id == outputDevice.id,
                  state.outputDevice?.uid == outputDevice.uid else {
                return false
            }
            state.outputSide = side
            state.renderContext?.outputSideRaw.store(side == .left ? 0 : 1, ordering: .relaxed)
            return true
        }
        if alreadySameRunning {
            return
        }

        let (previousDeviceID, settings, sessions, routings) = stateLock.withLock { state -> (
            AudioDeviceID,
            AudioSettings,
            [AudioAppSession],
            [String: ResolvedRouting]
        ) in
            (state.lastDrivenDeviceID, state.lastSettings, state.lastSessions, state.lastRoutings)
        }

        let detectedSampleRate = Self.readNominalSampleRate(deviceID: outputDevice.id)
            ?? outputDevice.sampleRate
        let renderContext = RenderEngineContext(
            maxSlots: Self.maxSlots,
            maxFrameChunk: Self.maxFrameChunk,
            outputSampleRate: detectedSampleRate,
            meterPair: meterPair
        )
        renderContext.outputSideRaw.store(side == .left ? 0 : 1, ordering: .relaxed)
        // 起動直後のスパイクを防ぐため、AudioDeviceStart 前にゲインとパラメーターを反映しておく。
        applyGlobalParameters(settings: settings, to: renderContext)

        // 旧 Tap を破棄してから新出力を開始するまでの空白時間で OS 側へフル音量素通りしないよう、
        // 先行してミュート維持用の Global Fallback Tap を張ってから旧側を停止する。
        let preExcluded = Self.readSystemExcludedProcessObjectIDs(selfPID: selfPID)
        let preGlobalTap = try? createGlobalFallbackTapHandle(
            excludedProcessObjectIDs: preExcluded,
            ringBuffer: renderContext.slot(at: Self.globalSlotIndex).ringBuffer
        )
        if let preGlobalTap {
            let tapSampleRate = Self.readTapSampleRate(tapID: preGlobalTap.tapID) ?? detectedSampleRate
            renderContext.activateSlot(
                at: Self.globalSlotIndex,
                gain: 1.0,
                routing: .stereo,
                inputSampleRate: tapSampleRate
            )
        }

        stopLocked()

        // 別の外部モニターへ切り替える場合・44.1kHz へ取り残されている場合・復旧リトライ時は、
        // 10秒タイムアウトとレート不整合を避けるため事前にサンプルレートを再初期化する。
        let needsRateRecovery = abs(detectedSampleRate - 44_100.0) < 1.0
        let shouldPreReset = preResetTimeline
            || needsRateRecovery
            || (previousDeviceID != kAudioObjectUnknown && previousDeviceID != outputDevice.id)
        if shouldPreReset {
            renderContext.outputSampleRate = Self.resetSampleRateTimeline(deviceID: outputDevice.id)
        }

        let clientData = Unmanaged.passUnretained(renderContext).toOpaque()
        var outputIOProcID: AudioDeviceIOProcID?
        let createIOStatus = AudioDeviceCreateIOProcID(
            outputDevice.id,
            outputRenderIOProc,
            clientData,
            &outputIOProcID
        )
        guard createIOStatus == noErr, let outputIOProcID else {
            if let preGlobalTap {
                destroyTapHandle(preGlobalTap)
            }
            throw DualDisplayAudioEngineError.ioProcCreationFailed(createIOStatus)
        }

        var startStatus = AudioDeviceStart(outputDevice.id, outputIOProcID)
        if startStatus != noErr && !shouldPreReset {
            renderContext.outputSampleRate = Self.resetSampleRateTimeline(deviceID: outputDevice.id)
            startStatus = AudioDeviceStart(outputDevice.id, outputIOProcID)
        }
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(outputDevice.id, outputIOProcID)
            if let preGlobalTap {
                destroyTapHandle(preGlobalTap)
            }
            throw DualDisplayAudioEngineError.deviceStartFailed(startStatus)
        }

        stateLock.withLock { state in
            state.isRunning = true
            state.outputDevice = outputDevice
            state.outputSide = side
            state.outputDeviceID = outputDevice.id
            state.lastDrivenDeviceID = outputDevice.id
            state.outputIOProcID = outputIOProcID
            state.renderContext = renderContext
            state.globalTap = preGlobalTap
            state.lastExcludedPIDObjects = preGlobalTap != nil ? preExcluded : []
        }

        syncTapsLocked(settings: settings, sessions: sessions, appRoutings: routings)
    }

    /// すべての Tap・IOProc・Aggregate Device を停止して破棄する。
    public func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stopLocked()
    }

    /// ロックや Tap 再同期を伴わず、グローバル音量・ミュート・バランスのみを即座に反映する（スライダードラッグ用高速経路）。
    public func updateGlobalParametersOnly(_ settings: AudioSettings, generation: UInt64) {
        let renderContext = stateLock.withLock { state -> RenderEngineContext? in
            guard generation >= state.settingsGeneration else { return nil }
            state.settingsGeneration = generation
            state.lastSettings = settings
            return state.renderContext
        }
        guard let renderContext else { return }
        applyGlobalParameters(settings: settings, to: renderContext)
    }

    /// 設定・セッション一覧・アプリ別ルーティングを音切れなくエンジンへ反映する。
    public func updateState(
        settings: AudioSettings,
        generation: UInt64,
        sessions: [AudioAppSession],
        appRoutings: [String: ResolvedRouting]
    ) {
        let (renderContext, effectiveSettings) = stateLock.withLock { state -> (RenderEngineContext?, AudioSettings) in
            if generation >= state.settingsGeneration {
                state.settingsGeneration = generation
                state.lastSettings = settings
            }
            state.lastSessions = sessions
            state.lastRoutings = appRoutings
            return (state.renderContext, state.lastSettings)
        }

        guard let renderContext else { return }
        applyGlobalParameters(settings: effectiveSettings, to: renderContext)

        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        let stillRunning = stateLock.withLock { $0.isRunning }
        guard stillRunning else { return }
        syncTapsLocked(settings: effectiveSettings, sessions: sessions, appRoutings: appRoutings)
    }

    /// 現在の左右出力ピークレベル（`0.0...1.0`）を返す。
    public func currentMeterLevels() -> (left: Float, right: Float) {
        meterPair.load()
    }

    /// 出力 IOProc の累計コールバック回数を返す（IO 停止検知用）。
    public func outputCallbackCount() -> UInt64 {
        stateLock.withLock { $0.renderContext }?.callbackCount.load(ordering: .relaxed) ?? 0
    }

    // MARK: - 内部ライフサイクル制御（lifecycleLock 保持前提）

    private func stopLocked() {
        let snapshot = stateLock.withLock { state -> (
            outputID: AudioDeviceID,
            outputProcID: AudioDeviceIOProcID?,
            appTaps: [TapHandle],
            globalTap: TapHandle?
        ) in
            let result = (
                state.outputDeviceID,
                state.outputIOProcID,
                Array(state.appTaps.values),
                state.globalTap
            )
            state.isRunning = false
            state.outputDevice = nil
            state.outputDeviceID = kAudioObjectUnknown
            state.outputIOProcID = nil
            state.appTaps.removeAll()
            state.globalTap = nil
            state.lastExcludedPIDObjects.removeAll()
            return result
        }

        for tap in snapshot.appTaps {
            destroyTapHandle(tap)
        }
        if let globalTap = snapshot.globalTap {
            destroyTapHandle(globalTap)
        }

        if snapshot.outputID != kAudioObjectUnknown, let procID = snapshot.outputProcID {
            AudioDeviceStop(snapshot.outputID, procID)
            AudioDeviceDestroyIOProcID(snapshot.outputID, procID)
        }

        stateLock.withLock { $0.renderContext = nil }
        meterPair.reset()
    }

    private func applyGlobalParameters(settings: AudioSettings, to context: RenderEngineContext) {
        let leftGain = AudioDSP.effectiveGain(
            volume: settings.leftVolume,
            muted: settings.masterMuted || settings.leftMuted
        )
        let rightGain = AudioDSP.effectiveGain(
            volume: settings.rightVolume,
            muted: settings.masterMuted || settings.rightMuted
        )

        context.leftDisplayGainBits.store(leftGain.bitPattern, ordering: .relaxed)
        context.rightDisplayGainBits.store(rightGain.bitPattern, ordering: .relaxed)
        context.stereoWidthBits.store(settings.stereoWidth.bitPattern, ordering: .relaxed)
        context.balanceBits.store(settings.balance.bitPattern, ordering: .relaxed)
        context.leftDelayMsBits.store(settings.leftDelayMs.bitPattern, ordering: .relaxed)
        context.rightDelayMsBits.store(settings.rightDelayMs.bitPattern, ordering: .relaxed)
        context.swapDisplays.store(settings.swapDisplays, ordering: .relaxed)
    }

    private func syncTapsLocked(
        settings: AudioSettings,
        sessions: [AudioAppSession],
        appRoutings: [String: ResolvedRouting]
    ) {
        guard let renderContext = stateLock.withLock({ $0.renderContext }) else { return }

        let activeSessionIDs = Set(sessions.map(\.id))
        var currentAppTaps = stateLock.withLock { $0.appTaps }

        // 終了・プロセス変更・既定音量(1.0)非ミュートへ戻ったセッションの個別 Tap を破棄し、
        // 通知音等の短命プロセスで Global Fallback Tap が再生成されないようにする。
        var removedKeys: [String] = []
        for (sessionID, handle) in currentAppTaps {
            if !activeSessionIDs.contains(sessionID) {
                removedKeys.append(sessionID)
                continue
            }
            let volume = settings.appVolumes[sessionID] ?? 1.0
            let muted = settings.appMuted[sessionID] ?? false
            if !(volume < 0.999 || muted) {
                removedKeys.append(sessionID)
                continue
            }
            if let matchingSession = sessions.first(where: { $0.id == sessionID }),
               matchingSession.processObjectIDs != handle.processObjectIDs {
                removedKeys.append(sessionID)
            }
        }
        for key in removedKeys {
            if let handle = currentAppTaps.removeValue(forKey: key) {
                renderContext.deactivateSlot(at: handle.slotIndex)
                destroyTapHandle(handle)
            }
        }

        // 個別音量またはミュートが設定されたアプリのみ個別 Tap を維持・生成し、その他は常設 Global Tap に任せる。
        var usedSlots = Set(currentAppTaps.values.map(\.slotIndex))
        for session in sessions {
            let volume = settings.appVolumes[session.id] ?? 1.0
            let muted = settings.appMuted[session.id] ?? false
            let needsDedicatedTap = volume < 0.999 || muted
            let appGain = AudioDSP.effectiveGain(volume: volume, muted: muted)
            let routing = appRoutings[session.id] ?? .stereo

            if let existing = currentAppTaps[session.id] {
                renderContext.updateSlotParameters(
                    at: existing.slotIndex,
                    gain: appGain,
                    routing: routing
                )
            } else if needsDedicatedTap,
                      let freeSlot = (1..<Self.maxSlots).first(where: { !usedSlots.contains($0) }),
                      !session.processObjectIDs.isEmpty {
                do {
                    let slot = renderContext.slot(at: freeSlot)
                    let handle = try createAppTapHandle(
                        session: session,
                        slotIndex: freeSlot,
                        ringBuffer: slot.ringBuffer
                    )
                    let sampleRate = Self.readTapSampleRate(tapID: handle.tapID) ?? renderContext.outputSampleRate
                    renderContext.activateSlot(
                        at: freeSlot,
                        gain: appGain,
                        routing: routing,
                        inputSampleRate: sampleRate
                    )
                    currentAppTaps[session.id] = handle
                    usedSlots.insert(freeSlot)
                } catch {
                    // 個別 Tap 作成に失敗したプロセスはフォールバック Global Tap で拾う。
                }
            }
        }

        let updatedAppTaps = currentAppTaps
        stateLock.withLock { $0.appTaps = updatedAppTaps }

        // 音漏れ防止のフォールバック Global Tap を同期する（個別 Tap 済み・自プロセス・VoiceIME 等を除外）。
        var excludedObjects: [AudioObjectID] = []
        for handle in currentAppTaps.values {
            excludedObjects.append(contentsOf: handle.processObjectIDs)
        }
        excludedObjects.append(contentsOf: Self.readSystemExcludedProcessObjectIDs(selfPID: selfPID))
        let sortedExcluded = Array(Set(excludedObjects)).sorted()

        let currentGlobal = stateLock.withLock { $0.globalTap }
        let lastExcluded = stateLock.withLock { $0.lastExcludedPIDObjects }
        if currentGlobal == nil || sortedExcluded != lastExcluded {
            if let oldGlobal = currentGlobal {
                renderContext.deactivateSlot(at: Self.globalSlotIndex)
                destroyTapHandle(oldGlobal)
            }
            if let newGlobal = try? createGlobalFallbackTapHandle(
                excludedProcessObjectIDs: sortedExcluded,
                ringBuffer: renderContext.slot(at: Self.globalSlotIndex).ringBuffer
            ) {
                let sampleRate = Self.readTapSampleRate(tapID: newGlobal.tapID) ?? renderContext.outputSampleRate
                renderContext.activateSlot(
                    at: Self.globalSlotIndex,
                    gain: 1.0,
                    routing: .stereo,
                    inputSampleRate: sampleRate
                )
                stateLock.withLock {
                    $0.globalTap = newGlobal
                    $0.lastExcludedPIDObjects = sortedExcluded
                }
            } else {
                stateLock.withLock {
                    $0.globalTap = nil
                    $0.lastExcludedPIDObjects = []
                }
            }
        }
    }

    // MARK: - CoreAudio SampleRate リセット & Process Tap 生成・破棄

    private static func setNominalSampleRate(deviceID: AudioDeviceID, rate: Double) -> OSStatus {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = rate
        return AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Double>.size),
            &value
        )
    }

    private static func waitForNominalSampleRate(
        deviceID: AudioDeviceID,
        expected: Double,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let actual = readNominalSampleRate(deviceID: deviceID),
               abs(actual - expected) < 1.0 {
                return true
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        if let actual = readNominalSampleRate(deviceID: deviceID),
           abs(actual - expected) < 1.0 {
            return true
        }
        return false
    }

    @discardableResult
    private static func resetSampleRateTimeline(
        deviceID: AudioDeviceID,
        maxWaitPerStep: TimeInterval = 0.40
    ) -> Double {
        let currentRate = readNominalSampleRate(deviceID: deviceID) ?? 48_000.0
        // 44.1kHz に取り残されていた場合も標準の 48kHz へ復帰させる。
        let targetRate: Double = (abs(currentRate - 44_100.0) < 1.0) ? 48_000.0 : currentRate
        let alternateRate: Double = (abs(targetRate - 48_000.0) < 1.0) ? 44_100.0 : 48_000.0

        _ = setNominalSampleRate(deviceID: deviceID, rate: alternateRate)
        _ = waitForNominalSampleRate(deviceID: deviceID, expected: alternateRate, timeout: maxWaitPerStep)
        Thread.sleep(forTimeInterval: 0.02)

        var restoreStatus = setNominalSampleRate(deviceID: deviceID, rate: targetRate)
        var restored = waitForNominalSampleRate(deviceID: deviceID, expected: targetRate, timeout: maxWaitPerStep)
        if !restored {
            restoreStatus = setNominalSampleRate(deviceID: deviceID, rate: targetRate)
            restored = waitForNominalSampleRate(deviceID: deviceID, expected: targetRate, timeout: maxWaitPerStep)
        }
        if restored {
            Thread.sleep(forTimeInterval: 0.03)
        } else if restoreStatus != noErr && abs(currentRate - targetRate) >= 1.0 {
            _ = setNominalSampleRate(deviceID: deviceID, rate: currentRate)
            _ = waitForNominalSampleRate(deviceID: deviceID, expected: currentRate, timeout: maxWaitPerStep)
        }

        return readNominalSampleRate(deviceID: deviceID) ?? targetRate
    }

    private func createAppTapHandle(
        session: AudioAppSession,
        slotIndex: Int,
        ringBuffer: LockFreeRingBuffer
    ) throws -> TapHandle {
        let tapDesc = CATapDescription(stereoMixdownOfProcesses: session.processObjectIDs)
        tapDesc.name = "AudioCTRL Tap - \(session.displayName)"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped

        return try buildTapHandle(
            description: tapDesc,
            namePrefix: "com.audioctrl.tap.\(session.id)",
            slotIndex: slotIndex,
            processObjectIDs: session.processObjectIDs,
            ringBuffer: ringBuffer
        )
    }

    private func createGlobalFallbackTapHandle(
        excludedProcessObjectIDs: [AudioObjectID],
        ringBuffer: LockFreeRingBuffer
    ) throws -> TapHandle {
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcessObjectIDs)
        tapDesc.name = "AudioCTRL Global Fallback Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped

        return try buildTapHandle(
            description: tapDesc,
            namePrefix: "com.audioctrl.tap.global",
            slotIndex: Self.globalSlotIndex,
            processObjectIDs: excludedProcessObjectIDs,
            ringBuffer: ringBuffer
        )
    }

    private func buildTapHandle(
        description: CATapDescription,
        namePrefix: String,
        slotIndex: Int,
        processObjectIDs: [AudioObjectID],
        ringBuffer: LockFreeRingBuffer
    ) throws -> TapHandle {
        var tapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(description, &tapID)
        guard tapStatus == noErr, tapID != kAudioObjectUnknown else {
            throw DualDisplayAudioEngineError.processTapCreationFailed(tapStatus)
        }

        let tapUID: String
        do {
            tapUID = try Self.readTapUID(tapID: tapID)
        } catch {
            AudioHardwareDestroyProcessTap(tapID)
            throw error
        }

        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceUIDKey: "\(namePrefix).\(UUID().uuidString)",
            kAudioAggregateDeviceNameKey: description.name,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: 1
                ]
            ]
        ]

        var aggregateID: AudioDeviceID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &aggregateID)
        guard aggStatus == noErr, aggregateID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(tapID)
            throw DualDisplayAudioEngineError.aggregateDeviceCreationFailed(aggStatus)
        }

        ringBuffer.reset()
        let inputContext = TapInputContext(
            ringBuffer: ringBuffer,
            maxFrameChunk: Self.maxFrameChunk
        )
        let clientData = Unmanaged.passUnretained(inputContext).toOpaque()

        var ioProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcID(
            aggregateID,
            tapInputIOProc,
            clientData,
            &ioProcID
        )
        guard procStatus == noErr, let ioProcID else {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw DualDisplayAudioEngineError.ioProcCreationFailed(procStatus)
        }

        let startStatus = AudioDeviceStart(aggregateID, ioProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw DualDisplayAudioEngineError.deviceStartFailed(startStatus)
        }

        return TapHandle(
            tapID: tapID,
            tapUID: tapUID,
            aggregateDeviceID: aggregateID,
            ioProcID: ioProcID,
            inputContext: inputContext,
            slotIndex: slotIndex,
            processObjectIDs: processObjectIDs
        )
    }

    private func destroyTapHandle(_ handle: TapHandle) {
        AudioDeviceStop(handle.aggregateDeviceID, handle.ioProcID)
        AudioDeviceDestroyIOProcID(handle.aggregateDeviceID, handle.ioProcID)
        AudioHardwareDestroyAggregateDevice(handle.aggregateDeviceID)
        AudioHardwareDestroyProcessTap(handle.tapID)
    }

    // MARK: - CoreAudio プロパティ読み取りヘルパー

    private static func readTapUID(tapID: AudioObjectID) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &dataSize, &value)
        guard status == noErr, let cfString = value?.takeRetainedValue() else {
            throw DualDisplayAudioEngineError.tapUIDUnavailable(status)
        }
        return cfString as String
    }

    private static func readTapSampleRate(tapID: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var dataSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(tapID, &address, 0, nil, &dataSize, &asbd) == noErr,
              asbd.mSampleRate > 0.0 else {
            return nil
        }
        return asbd.mSampleRate
    }

    private static func readNominalSampleRate(deviceID: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Double = 0.0
        var dataSize = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &value) == noErr,
              value > 0.0 else {
            return nil
        }
        return value
    }

    /// 自プロセスおよび VoiceIME 等、Global Fallback Tap から常に除外すべきプロセスオブジェクト ID 一覧を返す。
    private static func readSystemExcludedProcessObjectIDs(selfPID: pid_t) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.stride
        var objectIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &objectIDs
        ) == noErr else {
            return []
        }

        var pidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var bundleAddress = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var excluded: [AudioObjectID] = []
        for objectID in objectIDs {
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            if AudioObjectGetPropertyData(objectID, &pidAddress, 0, nil, &pidSize, &pid) == noErr,
               pid == selfPID {
                excluded.append(objectID)
                continue
            }

            var value: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(objectID, &bundleAddress, 0, nil, &bundleSize, &value) == noErr,
               let bundleID = value?.takeRetainedValue() as String?,
               tapExcludedBundleIDs.contains(bundleID) {
                excluded.append(objectID)
            }
        }
        return Array(Set(excluded)).sorted()
    }
}

// MARK: - リアルタイム入力コンテキスト（Tap IOProc）

/// 入力 Tap のコールバックから `LockFreeRingBuffer` へ書き込むリアルタイム安全コンテキスト。
private final class TapInputContext: @unchecked Sendable {
    let ringBuffer: LockFreeRingBuffer
    let maxFrameChunk: Int
    /// non-interleaved やモノラル入力をステレオインターリーブへ変換する事前確保済みバッファ。
    let scratchInterleaved: UnsafeMutablePointer<Float>

    init(ringBuffer: LockFreeRingBuffer, maxFrameChunk: Int) {
        self.ringBuffer = ringBuffer
        self.maxFrameChunk = maxFrameChunk
        let capacity = maxFrameChunk * LockFreeRingBuffer.channelsPerFrame
        self.scratchInterleaved = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        self.scratchInterleaved.initialize(repeating: 0.0, count: capacity)
    }

    deinit {
        scratchInterleaved.deinitialize(count: maxFrameChunk * LockFreeRingBuffer.channelsPerFrame)
        scratchInterleaved.deallocate()
    }
}

/// 入力 Tap 用 C 呼び出し規約 IOProc（ロック・ヒープ確保・ARC なし）。
private let tapInputIOProc: AudioDeviceIOProc = {
    _, _, inInputData, _, _, _, clientData in
    guard let clientData else { return noErr }
    let context = Unmanaged<TapInputContext>.fromOpaque(clientData).takeUnretainedValue()
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
    guard buffers.count > 0 else { return noErr }

    if buffers.count == 1 && buffers[0].mNumberChannels == 2 {
        guard let raw = buffers[0].mData else { return noErr }
        let frameCount = Int(buffers[0].mDataByteSize) / (MemoryLayout<Float>.size * 2)
        guard frameCount > 0 else { return noErr }
        let ptr = raw.assumingMemoryBound(to: Float.self)
        context.ringBuffer.write(from: ptr, frameCount: frameCount)
        return noErr
    }

    // non-interleaved（2 バッファ以上）やモノラル入力を事前確保済みバッファでインターリーブステレオ化する。
    let firstBuffer = buffers[0]
    let channels0 = max(1, Int(firstBuffer.mNumberChannels))
    let totalFrames = Int(firstBuffer.mDataByteSize) / (MemoryLayout<Float>.size * channels0)
    guard totalFrames > 0 else { return noErr }

    var offset = 0
    while offset < totalFrames {
        let chunk = min(context.maxFrameChunk, totalFrames - offset)
        if buffers.count >= 2,
           let leftRaw = buffers[0].mData,
           let rightRaw = buffers[1].mData {
            let leftPtr = leftRaw.assumingMemoryBound(to: Float.self).advanced(by: offset)
            let rightPtr = rightRaw.assumingMemoryBound(to: Float.self).advanced(by: offset)
            for i in 0..<chunk {
                let dstIdx = i * 2
                context.scratchInterleaved[dstIdx] = leftPtr[i]
                context.scratchInterleaved[dstIdx + 1] = rightPtr[i]
            }
        } else if let monoRaw = buffers[0].mData {
            let monoPtr = monoRaw.assumingMemoryBound(to: Float.self)
            for i in 0..<chunk {
                let srcIdx = (offset + i) * channels0
                let sample = monoPtr[srcIdx]
                let dstIdx = i * 2
                context.scratchInterleaved[dstIdx] = sample
                context.scratchInterleaved[dstIdx + 1] = sample
            }
        }
        context.ringBuffer.write(from: context.scratchInterleaved, frameCount: chunk)
        offset += chunk
    }

    return noErr
}

// MARK: - リアルタイム出力レンダリングコンテキスト（Output IOProc）

/// 1つの Tap スロットに対応するリングバッファと状態。
private final class TapSlotState: @unchecked Sendable {
    /// 48kHz で約 340ms 分のリングバッファ容量。
    static let ringCapacityFrames = 16_384

    let ringBuffer = LockFreeRingBuffer(capacityFrames: ringCapacityFrames)
    let isActive = Atomic<Bool>(false)
    let gainBits = Atomic<UInt32>(Float(1.0).bitPattern)
    /// `0 = .stereo`, `1 = .leftOnly`, `2 = .rightOnly`
    let routingRaw = Atomic<UInt32>(0)
    let inputSampleRateBits = Atomic<UInt64>(Double(48_000.0).bitPattern)

    // 以下は出力 IOProc スレッド専用の線形補間リサンプリング状態。
    var resamplePhase: Double = 0.0

    func resetResampler() {
        resamplePhase = 0.0
    }
}

/// 左右ピークレベルをリアルタイムスレッドと UI スレッド間でロックフリーに共有するペア。
private final class AtomicMeterPair: @unchecked Sendable {
    private let leftBits = Atomic<UInt32>(Float(0.0).bitPattern)
    private let rightBits = Atomic<UInt32>(Float(0.0).bitPattern)

    func store(left: Float, right: Float) {
        leftBits.store(left.bitPattern, ordering: .relaxed)
        rightBits.store(right.bitPattern, ordering: .relaxed)
    }

    func load() -> (left: Float, right: Float) {
        let left = Float(bitPattern: leftBits.load(ordering: .relaxed))
        let right = Float(bitPattern: rightBits.load(ordering: .relaxed))
        return (left, right)
    }

    func reset() {
        leftBits.store(Float(0.0).bitPattern, ordering: .releasing)
        rightBits.store(Float(0.0).bitPattern, ordering: .releasing)
    }
}

/// 出力 Aggregate Device の IOProc が参照するロックフリー・ヒープ確保なしのレンダリングコンテキスト。
private final class RenderEngineContext: @unchecked Sendable {
    let maxSlots: Int
    let maxFrameChunk: Int
    var outputSampleRate: Double
    let slots: [TapSlotState]

    let leftDisplayGainBits = Atomic<UInt32>(Float(0.0).bitPattern)
    let rightDisplayGainBits = Atomic<UInt32>(Float(0.0).bitPattern)
    let stereoWidthBits = Atomic<UInt64>(Double(1.0).bitPattern)
    let balanceBits = Atomic<UInt64>(Double(0.0).bitPattern)
    let leftDelayMsBits = Atomic<UInt64>(Double(0.0).bitPattern)
    let rightDelayMsBits = Atomic<UInt64>(Double(0.0).bitPattern)
    let swapDisplays = Atomic<Bool>(false)
    let outputSideRaw = Atomic<UInt32>(0)

    let meterPair: AtomicMeterPair
    let callbackCount = Atomic<UInt64>(0)
    var smoothedScale: Float = 0.0

    // 出力 IOProc スレッド専用の事前確保済みスクラッチバッファとディレイライン。
    let readScratch: UnsafeMutablePointer<Float>
    let mixCh0: UnsafeMutablePointer<Float>
    let mixCh1: UnsafeMutablePointer<Float>
    let mixCh2: UnsafeMutablePointer<Float>
    let mixCh3: UnsafeMutablePointer<Float>

    var delayCh0: DelayLine
    var delayCh1: DelayLine
    var delayCh2: DelayLine
    var delayCh3: DelayLine

    init(
        maxSlots: Int,
        maxFrameChunk: Int,
        outputSampleRate: Double,
        meterPair: AtomicMeterPair
    ) {
        self.maxSlots = maxSlots
        self.maxFrameChunk = maxFrameChunk
        self.outputSampleRate = outputSampleRate
        self.meterPair = meterPair
        self.slots = (0..<maxSlots).map { _ in TapSlotState() }

        // リサンプリング時のオーバーリード余裕を含めて確保する。
        let readCapacity = maxFrameChunk * 4 * LockFreeRingBuffer.channelsPerFrame
        self.readScratch = UnsafeMutablePointer<Float>.allocate(capacity: readCapacity)
        self.readScratch.initialize(repeating: 0.0, count: readCapacity)

        self.mixCh0 = UnsafeMutablePointer<Float>.allocate(capacity: maxFrameChunk)
        self.mixCh1 = UnsafeMutablePointer<Float>.allocate(capacity: maxFrameChunk)
        self.mixCh2 = UnsafeMutablePointer<Float>.allocate(capacity: maxFrameChunk)
        self.mixCh3 = UnsafeMutablePointer<Float>.allocate(capacity: maxFrameChunk)
        self.mixCh0.initialize(repeating: 0.0, count: maxFrameChunk)
        self.mixCh1.initialize(repeating: 0.0, count: maxFrameChunk)
        self.mixCh2.initialize(repeating: 0.0, count: maxFrameChunk)
        self.mixCh3.initialize(repeating: 0.0, count: maxFrameChunk)

        self.delayCh0 = DelayLine(sampleRate: outputSampleRate)
        self.delayCh1 = DelayLine(sampleRate: outputSampleRate)
        self.delayCh2 = DelayLine(sampleRate: outputSampleRate)
        self.delayCh3 = DelayLine(sampleRate: outputSampleRate)
    }

    deinit {
        let readCapacity = maxFrameChunk * 4 * LockFreeRingBuffer.channelsPerFrame
        readScratch.deinitialize(count: readCapacity)
        readScratch.deallocate()

        mixCh0.deinitialize(count: maxFrameChunk)
        mixCh1.deinitialize(count: maxFrameChunk)
        mixCh2.deinitialize(count: maxFrameChunk)
        mixCh3.deinitialize(count: maxFrameChunk)
        mixCh0.deallocate()
        mixCh1.deallocate()
        mixCh2.deallocate()
        mixCh3.deallocate()
    }

    func slot(at index: Int) -> TapSlotState {
        slots[index]
    }

    func activateSlot(
        at index: Int,
        gain: Float,
        routing: ResolvedRouting,
        inputSampleRate: Double
    ) {
        let slot = slots[index]
        slot.resetResampler()
        slot.gainBits.store(gain.bitPattern, ordering: .relaxed)
        slot.routingRaw.store(Self.encodeRouting(routing), ordering: .relaxed)
        slot.inputSampleRateBits.store(inputSampleRate.bitPattern, ordering: .relaxed)
        slot.isActive.store(true, ordering: .releasing)
    }

    func updateSlotParameters(at index: Int, gain: Float, routing: ResolvedRouting) {
        let slot = slots[index]
        slot.gainBits.store(gain.bitPattern, ordering: .relaxed)
        slot.routingRaw.store(Self.encodeRouting(routing), ordering: .relaxed)
    }

    func deactivateSlot(at index: Int) {
        let slot = slots[index]
        slot.isActive.store(false, ordering: .releasing)
        slot.ringBuffer.reset()
    }

    static func encodeRouting(_ routing: ResolvedRouting) -> UInt32 {
        switch routing {
        case .stereo: return 0
        case .leftOnly: return 1
        case .rightOnly: return 2
        }
    }

    static func decodeRouting(_ raw: UInt32) -> ResolvedRouting {
        switch raw {
        case 1: return .leftOnly
        case 2: return .rightOnly
        default: return .stereo
        }
    }
}

/// 出力 2ch ステレオデバイス用 C 呼び出し規約 IOProc（ロック・ヒープ確保・ARC なし）。
private let outputRenderIOProc: AudioDeviceIOProc = {
    _, _, _, _, outOutputData, _, clientData in
    guard let clientData else { return noErr }
    let context = Unmanaged<RenderEngineContext>.fromOpaque(clientData).takeUnretainedValue()
    let buffers = UnsafeMutableAudioBufferListPointer(outOutputData)
    guard buffers.count > 0 else { return noErr }

    let firstBuffer = buffers[0]
    let channelsFirst = max(1, Int(firstBuffer.mNumberChannels))
    let totalFrames = Int(firstBuffer.mDataByteSize) / (MemoryLayout<Float>.size * channelsFirst)
    guard totalFrames > 0 else { return noErr }
    context.callbackCount.wrappingAdd(1, ordering: .relaxed)

    let leftDisplayGain = Float(bitPattern: context.leftDisplayGainBits.load(ordering: .relaxed))
    let rightDisplayGain = Float(bitPattern: context.rightDisplayGainBits.load(ordering: .relaxed))
    let balance = Double(bitPattern: context.balanceBits.load(ordering: .relaxed))
    let leftDelayMs = Double(bitPattern: context.leftDelayMsBits.load(ordering: .relaxed))
    let rightDelayMs = Double(bitPattern: context.rightDelayMsBits.load(ordering: .relaxed))

    if context.delayCh0.delayMs != leftDelayMs {
        context.delayCh0.setDelay(ms: leftDelayMs)
        context.delayCh1.setDelay(ms: leftDelayMs)
    }
    if context.delayCh2.delayMs != rightDelayMs {
        context.delayCh2.setDelay(ms: rightDelayMs)
        context.delayCh3.setDelay(ms: rightDelayMs)
    }

    var peakLeft: Float = 0.0
    var peakRight: Float = 0.0

    var offset = 0
    while offset < totalFrames {
        let chunkFrames = min(context.maxFrameChunk, totalFrames - offset)

        for i in 0..<chunkFrames {
            context.mixCh0[i] = 0.0
            context.mixCh1[i] = 0.0
        }

        // アクティブな全 Tap スロットを読み出し、リサンプリング・バランス・ミキシングを行う。
        for slotIndex in 0..<context.maxSlots {
            let slot = context.slots[slotIndex]
            guard slot.isActive.load(ordering: .acquiring) else { continue }

            let appGain = Float(bitPattern: slot.gainBits.load(ordering: .relaxed))
            let inSampleRate = Double(bitPattern: slot.inputSampleRateBits.load(ordering: .relaxed))

            let needsResample = abs(inSampleRate - context.outputSampleRate) > 1.0 && inSampleRate > 0.0
            if !needsResample {
                slot.ringBuffer.read(into: context.readScratch, frameCount: chunkFrames)
                for i in 0..<chunkFrames {
                    let inL = context.readScratch[i * 2] * appGain
                    let inR = context.readScratch[i * 2 + 1] * appGain
                    let routed = AudioDSP.routeAndMix(
                        left: inL,
                        right: inR,
                        routing: .leftOnly,
                        stereoWidth: 1.0,
                        balance: balance
                    )
                    context.mixCh0[i] += routed.ch0
                    context.mixCh1[i] += routed.ch1
                }
            } else {
                // 入力と出力のサンプルレートが異なる場合は線形補間リサンプリングを行う。
                let ratio = inSampleRate / context.outputSampleRate
                let endPhase = slot.resamplePhase + Double(chunkFrames) * ratio
                let maxReadable = context.maxFrameChunk * 4
                let framesToConsume = min(maxReadable, max(0, Int(floor(endPhase))))

                if framesToConsume > 0 {
                    slot.ringBuffer.read(into: context.readScratch, frameCount: framesToConsume)
                }

                for i in 0..<chunkFrames {
                    let pos = slot.resamplePhase + Double(i) * ratio
                    let idx0 = Int(floor(pos))
                    let frac = Float(pos - Double(idx0))

                    let s0L: Float
                    let s0R: Float
                    let s1L: Float
                    let s1R: Float

                    if framesToConsume > 0 {
                        let clamped0 = min(max(0, idx0), framesToConsume - 1)
                        let clamped1 = min(clamped0 + 1, framesToConsume - 1)
                        s0L = context.readScratch[clamped0 * 2]
                        s0R = context.readScratch[clamped0 * 2 + 1]
                        s1L = context.readScratch[clamped1 * 2]
                        s1R = context.readScratch[clamped1 * 2 + 1]
                    } else {
                        s0L = 0.0
                        s0R = 0.0
                        s1L = 0.0
                        s1R = 0.0
                    }

                    let inL = (s0L + (s1L - s0L) * frac) * appGain
                    let inR = (s0R + (s1R - s0R) * frac) * appGain
                    let routed = AudioDSP.routeAndMix(
                        left: inL,
                        right: inR,
                        routing: .leftOnly,
                        stereoWidth: 1.0,
                        balance: balance
                    )
                    context.mixCh0[i] += routed.ch0
                    context.mixCh1[i] += routed.ch1
                }

                slot.resamplePhase = endPhase - Double(framesToConsume)
            }
        }

        // 現在の出力側に応じたゲイン（1-pole スムージング付き）とソフトリミッターを適用して 2ch 出力へ書き込む。
        let isRightSide = context.outputSideRaw.load(ordering: .relaxed) != 0
        let targetScale = isRightSide ? rightDisplayGain : leftDisplayGain
        var currentScale = context.smoothedScale

        for i in 0..<chunkFrames {
            currentScale += (targetScale - currentScale) * 0.002
            let outFrame = offset + i
            let rawL = context.mixCh0[i] * currentScale
            let rawR = context.mixCh1[i] * currentScale

            let outL = AudioDSP.softLimit(rawL)
            let outR = AudioDSP.softLimit(rawR)

            if isRightSide {
                peakRight = max(peakRight, abs(outL), abs(outR))
            } else {
                peakLeft = max(peakLeft, abs(outL), abs(outR))
            }

            writeStereoFrame(
                buffers: buffers,
                frameIndex: outFrame,
                left: outL,
                right: outR
            )
        }
        context.smoothedScale = currentScale

        offset += chunkFrames
    }

    context.meterPair.store(left: peakLeft, right: peakRight)
    return noErr
}

/// `AudioBufferList` のバッファレイアウト（2ch interleaved / 2x1ch non-interleaved）に応じて 2ch サンプルを書き込む。
@inline(__always)
private func writeStereoFrame(
    buffers: UnsafeMutableAudioBufferListPointer,
    frameIndex: Int,
    left: Float,
    right: Float
) {
    if buffers.count == 1 {
        guard let raw = buffers[0].mData else { return }
        let ptr = raw.assumingMemoryBound(to: Float.self)
        let channels = Int(buffers[0].mNumberChannels)
        let base = frameIndex * channels
        if channels >= 2 {
            ptr[base] = left
            ptr[base + 1] = right
        } else if channels == 1 {
            ptr[base] = (left + right) * 0.5
        }
    } else if buffers.count >= 2 {
        if let p0 = buffers[0].mData { p0.assumingMemoryBound(to: Float.self)[frameIndex] = left }
        if let p1 = buffers[1].mData { p1.assumingMemoryBound(to: Float.self)[frameIndex] = right }
    }
}
