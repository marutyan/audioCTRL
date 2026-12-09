import CoreAudio
import Foundation
import Synchronization
import os

/// CoreAudio の出力デバイス情報を表す値型。
public struct AudioOutputDevice: Identifiable, Sendable, Equatable {
    /// CoreAudio のデバイスオブジェクト ID。
    public let id: AudioDeviceID
    /// デバイス固有の永続的な UID。
    public let uid: String
    /// ユーザーに表示するデバイス名。
    public let name: String
    /// 出力チャンネル総数。
    public let channelCount: Int
    /// トランスポート種別（`kAudioDeviceTransportType*`）。
    public let transportType: UInt32
    /// 公称サンプルレート [Hz]。
    public let sampleRate: Double

    /// Bluetooth オーディオ出力デバイス（イヤホン・ヘッドホン・スピーカー等、Classic / LE Audio）かどうか。
    public var isBluetooth: Bool {
        channelCount > 0
            && (transportType == kAudioDeviceTransportTypeBluetooth
                || transportType == kAudioDeviceTransportTypeBluetoothLE)
    }

    /// 出力デバイス情報を初期化する。
    public init(
        id: AudioDeviceID,
        uid: String,
        name: String,
        channelCount: Int,
        transportType: UInt32,
        sampleRate: Double
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.channelCount = channelCount
        self.transportType = transportType
        self.sampleRate = sampleRate
    }
}

/// 左右ディスプレイ用デバイスの解決結果とバイパス判定。
public struct ResolvedDevicePair: Sendable, Equatable {
    /// 左ディスプレイ用として解決されたデバイス。
    public let left: AudioOutputDevice?
    /// 右ディスプレイ用として解決されたデバイス。
    public let right: AudioOutputDevice?

    /// 左右2台の異なる出力デバイスが揃っている場合は `true`。
    public var isReady: Bool {
        guard let left, let right else { return false }
        return left.id != right.id
    }

    /// 2台が揃っておらずバイパスすべき状態かどうか。
    public var isBypassed: Bool {
        !isReady
    }

    /// 解決結果を初期化する。
    public init(left: AudioOutputDevice?, right: AudioOutputDevice?) {
        self.left = left
        self.right = right
    }
}

/// CoreAudio 出力デバイスの列挙・変更監視・テストチャイム再生を担うマネージャ。
public final class AudioDeviceManager: @unchecked Sendable {
    private struct ListenerBlockBox: @unchecked Sendable {
        let block: AudioObjectPropertyListenerBlock
    }

    private struct State: Sendable {
        var devices: [AudioOutputDevice] = []
        var isMonitoring = false
        var listenerBlock: ListenerBlockBox?
        var onDevicesChanged: (@Sendable ([AudioOutputDevice]) -> Void)?
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private let listenerQueue = DispatchQueue(label: "com.audioctrl.device-manager", qos: .userInitiated)

    /// 出力デバイス一覧が変化した際に呼ばれるコールバック。
    public var onDevicesChanged: (@Sendable ([AudioOutputDevice]) -> Void)? {
        get { stateLock.withLock { $0.onDevicesChanged } }
        set { stateLock.withLock { $0.onDevicesChanged = newValue } }
    }

    /// 現在キャッシュされている出力デバイス一覧。
    public var outputDevices: [AudioOutputDevice] {
        stateLock.withLock { $0.devices }
    }

    /// デバイスマネージャを初期化し、初回のデバイス列挙を行う。
    public init() {
        _ = refreshDevices()
    }

    deinit {
        stopMonitoring()
    }

    /// `kAudioHardwarePropertyDevices` の変更監視を開始する。
    public func startMonitoring() {
        let shouldRegister = stateLock.withLock { state -> Bool in
            if state.isMonitoring { return false }
            state.isMonitoring = true
            return true
        }
        guard shouldRegister else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let previous = self.stateLock.withLock { $0.devices }
            let updated = self.refreshDevices()
            guard updated != previous else { return }
            let callback = self.stateLock.withLock { $0.onDevicesChanged }
            callback?(updated)
        }

        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
        if status == noErr {
            let box = ListenerBlockBox(block: block)
            stateLock.withLock { $0.listenerBlock = box }
        } else {
            stateLock.withLock { $0.isMonitoring = false }
        }

        _ = refreshDevices()
    }

    /// `kAudioHardwarePropertyDevices` の変更監視を停止する。
    public func stopMonitoring() {
        let box = stateLock.withLock { state -> ListenerBlockBox? in
            guard state.isMonitoring else { return nil }
            state.isMonitoring = false
            let existing = state.listenerBlock
            state.listenerBlock = nil
            return existing
        }
        guard let box else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            box.block
        )
    }

    /// CoreAudio から現在の出力デバイス一覧を再取得して返す。
    @discardableResult
    public func refreshDevices() -> [AudioOutputDevice] {
        let enumerated = Self.enumerateOutputDevices()
        stateLock.withLock { state in
            state.devices = enumerated
        }
        return enumerated
    }

    /// 左右のデバイス UID から `AudioOutputDevice` を解決し、2台揃っているかを判定する。
    public func resolveDevices(leftUID: String?, rightUID: String?) -> ResolvedDevicePair {
        let devices = outputDevices
        let left = leftUID.flatMap { uid in devices.first(where: { $0.uid == uid }) }
        let right = rightUID.flatMap { uid in devices.first(where: { $0.uid == uid }) }
        return ResolvedDevicePair(left: left, right: right)
    }

    /// 現在のデフォルトシステム効果音出力デバイス ID を取得する。
    public func getDefaultSystemOutputDeviceID() -> AudioDeviceID? {
        readDefaultDevice(selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
    }

    /// デフォルトのシステム効果音出力デバイスを変更する。
    @discardableResult
    public func setDefaultSystemOutputDevice(deviceID: AudioDeviceID) -> Bool {
        writeDefaultDevice(selector: kAudioHardwarePropertyDefaultSystemOutputDevice, deviceID: deviceID)
    }

    /// 現在のデフォルトオーディオ出力デバイス ID を取得する。
    public func getDefaultOutputDeviceID() -> AudioDeviceID? {
        readDefaultDevice(selector: kAudioHardwarePropertyDefaultOutputDevice)
    }

    /// デフォルトオーディオ出力デバイスを変更する。
    @discardableResult
    public func setDefaultOutputDevice(deviceID: AudioDeviceID) -> Bool {
        writeDefaultDevice(selector: kAudioHardwarePropertyDefaultOutputDevice, deviceID: deviceID)
    }

    private func readDefaultDevice(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }
        return deviceID
    }

    private func writeDefaultDevice(selector: AudioObjectPropertySelector, deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var targetID = deviceID
        let dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            dataSize,
            &targetID
        )
        return status == noErr
    }

    /// DisplayPort Audio のタイムライン詰まりを解消するためサンプルレートを一時的にトグルして元へ戻す。
    public func resetSampleRateTimeline(deviceID: AudioDeviceID) {
        let originalRate = Self.readNominalSampleRate(deviceID: deviceID) ?? 48_000.0
        let alternateRate: Double = (originalRate == 44_100.0) ? 48_000.0 : 44_100.0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var temp = alternateRate
        _ = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Double>.size),
            &temp
        )
        Thread.sleep(forTimeInterval: 0.25)
        var restore = originalRate
        _ = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Double>.size),
            &restore
        )
        Thread.sleep(forTimeInterval: 0.25)
    }

    /// 指定した出力デバイスへ 0.5 秒のフェードイン/アウト付きサイン波テストチャイムを再生する。
    /// - Returns: 再生開始に成功した場合は `true`、デバイス応答失敗時は `false`。
    @discardableResult
    public func playTestTone(deviceID: AudioDeviceID, frequency: Double) async -> Bool {
        guard frequency > 0.0, frequency.isFinite else { return false }
        guard let sampleRate = Self.readNominalSampleRate(deviceID: deviceID), sampleRate > 0.0 else {
            return false
        }

        let context = TestToneContext(sampleRate: sampleRate, frequency: frequency, durationSeconds: 0.5)
        let clientData = Unmanaged.passRetained(context).toOpaque()

        var procID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcID(
            deviceID,
            testToneIOProc,
            clientData,
            &procID
        )
        guard createStatus == noErr, let procID else {
            Unmanaged<TestToneContext>.fromOpaque(clientData).release()
            return false
        }

        var startStatus = AudioDeviceStart(deviceID, procID)
        if startStatus != noErr {
            resetSampleRateTimeline(deviceID: deviceID)
            startStatus = AudioDeviceStart(deviceID, procID)
        }
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, procID)
            Unmanaged<TestToneContext>.fromOpaque(clientData).release()
            return false
        }

        let cleanup: @Sendable () -> Void = {
            guard context.tryBeginCleanup() else { return }
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
            Unmanaged.passUnretained(context).release()
        }

        await withTaskCancellationHandler {
            try? await Task.sleep(for: .milliseconds(520))
            cleanup()
        } onCancel: {
            cleanup()
        }
        return true
    }

    // MARK: - CoreAudio 列挙ヘルパー

    private static func enumerateOutputDevices() -> [AudioOutputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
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

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.stride
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return []
        }

        var result: [AudioOutputDevice] = []
        result.reserveCapacity(deviceIDs.count)

        for deviceID in deviceIDs {
            if isHiddenDevice(deviceID: deviceID) { continue }
            let channelCount = readOutputChannelCount(deviceID: deviceID)
            guard channelCount > 0 else { continue }
            guard let uid = readStringProperty(
                objectID: deviceID,
                selector: kAudioDevicePropertyDeviceUID
            ), !uid.hasPrefix("com.audioctrl.") else {
                continue
            }

            let name = readStringProperty(
                objectID: deviceID,
                selector: kAudioObjectPropertyName
            ) ?? uid
            let transportType = readUInt32Property(
                objectID: deviceID,
                selector: kAudioDevicePropertyTransportType
            ) ?? 0
            if transportType == kAudioDeviceTransportTypeAggregate { continue }
            let sampleRate = readNominalSampleRate(deviceID: deviceID) ?? 48_000.0

            result.append(
                AudioOutputDevice(
                    id: deviceID,
                    uid: uid,
                    name: name,
                    channelCount: channelCount,
                    transportType: transportType,
                    sampleRate: sampleRate
                )
            )
        }

        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func isHiddenDevice(deviceID: AudioDeviceID) -> Bool {
        (readUInt32Property(objectID: deviceID, selector: kAudioDevicePropertyIsHidden) ?? 0) != 0
    }

    private static func readOutputChannelCount(deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= MemoryLayout<AudioBufferList>.size else {
            return 0
        }

        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawBuffer) == noErr else {
            return 0
        }

        let bufferList = rawBuffer.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func readStringProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value) == noErr,
              let cfString = value?.takeRetainedValue() else {
            return nil
        }
        return cfString as String
    }

    private static func readUInt32Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value) == noErr else {
            return nil
        }
        return value
    }

    private static func readNominalSampleRate(deviceID: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Double = 0
        var dataSize = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &value) == noErr else {
            return nil
        }
        return value
    }
}

// MARK: - テストチャイム用リアルタイム IOProc

/// テストチャイム再生の進捗と波形パラメータを保持するリアルタイム安全コンテキスト。
private final class TestToneContext: @unchecked Sendable {
    let sampleRate: Double
    let frequency: Double
    let totalFrames: UInt64
    let fadeInFrames: UInt64
    let fadeOutFrames: UInt64
    let amplitude: Float = 0.25
    let frameCursor = Atomic<UInt64>(0)
    private let stopped = Atomic<Bool>(false)

    init(sampleRate: Double, frequency: Double, durationSeconds: Double) {
        self.sampleRate = sampleRate
        self.frequency = frequency
        self.totalFrames = UInt64((sampleRate * durationSeconds).rounded())
        self.fadeInFrames = max(1, UInt64((sampleRate * 0.02).rounded()))
        self.fadeOutFrames = max(1, UInt64((sampleRate * 0.05).rounded()))
    }

    func tryBeginCleanup() -> Bool {
        let (exchanged, _) = stopped.compareExchange(
            expected: false,
            desired: true,
            ordering: .acquiringAndReleasing
        )
        return exchanged
    }
}

/// テストチャイム用 C 呼び出し規約 IOProc（ロック・ヒープ確保・ARC なし）。
private let testToneIOProc: AudioDeviceIOProc = {
    _, _, _, _, outOutputData, _, clientData in
    guard let clientData else { return noErr }
    let context = Unmanaged<TestToneContext>.fromOpaque(clientData).takeUnretainedValue()
    let buffers = UnsafeMutableAudioBufferListPointer(outOutputData)
    guard buffers.count > 0 else { return noErr }

    // 1フレームあたりのバイト数とチャンネル数から総フレーム数を算出する。
    let firstBuffer = buffers[0]
    let channelsPerFirst = max(1, Int(firstBuffer.mNumberChannels))
    let frameCount = Int(firstBuffer.mDataByteSize) / (MemoryLayout<Float>.size * channelsPerFirst)
    guard frameCount > 0 else { return noErr }

    let startFrame = context.frameCursor.add(UInt64(frameCount), ordering: .relaxed).oldValue
    let twoPiFreqOverRate = 2.0 * Double.pi * context.frequency / context.sampleRate

    for frame in 0..<frameCount {
        let globalFrame = startFrame + UInt64(frame)
        let sample: Float
        if globalFrame < context.totalFrames {
            var envelope = 1.0
            if globalFrame < context.fadeInFrames {
                envelope = Double(globalFrame) / Double(context.fadeInFrames)
            } else if globalFrame > context.totalFrames - context.fadeOutFrames {
                let remaining = context.totalFrames - globalFrame
                envelope = Double(remaining) / Double(context.fadeOutFrames)
            }
            sample = Float(sin(twoPiFreqOverRate * Double(globalFrame)) * envelope) * context.amplitude
        } else {
            sample = 0.0
        }

        for bufferIndex in 0..<buffers.count {
            guard let rawData = buffers[bufferIndex].mData else { continue }
            let floatPtr = rawData.assumingMemoryBound(to: Float.self)
            let channels = Int(buffers[bufferIndex].mNumberChannels)
            let base = frame * channels
            for ch in 0..<channels {
                floatPtr[base + ch] = sample
            }
        }
    }

    return noErr
}
