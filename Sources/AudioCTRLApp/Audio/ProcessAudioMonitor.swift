import AppKit
import CoreAudio
import Darwin
import Foundation
import os

/// オーディオ出力中のアプリケーション単位セッション情報（親 GUI アプリへ名寄せ済み）。
public struct AudioAppSession: Identifiable, @unchecked Sendable, Equatable {
    /// セッション識別子（`bundleID` 優先、無ければ `"pid:\(parentPID)"`）。
    public let id: String
    /// UI 表示用のアプリケーション名。
    public let displayName: String
    /// アプリケーションのバンドル ID。
    public let bundleID: String?
    /// 名寄せ先の親 GUI アプリケーション PID（見つからない場合は自身の PID）。
    public let parentPID: Int32
    /// このアプリに紐づく CoreAudio プロセスオブジェクト ID 一覧。
    public let processObjectIDs: [AudioObjectID]
    /// アプリケーションアイコン。
    public let icon: NSImage?

    /// セッション情報を初期化する。
    public init(
        id: String,
        displayName: String,
        bundleID: String?,
        parentPID: Int32,
        processObjectIDs: [AudioObjectID],
        icon: NSImage?
    ) {
        self.id = id
        self.displayName = displayName
        self.bundleID = bundleID
        self.parentPID = parentPID
        self.processObjectIDs = processObjectIDs
        self.icon = icon
    }

    public static func == (lhs: AudioAppSession, rhs: AudioAppSession) -> Bool {
        lhs.id == rhs.id
            && lhs.displayName == rhs.displayName
            && lhs.bundleID == rhs.bundleID
            && lhs.parentPID == rhs.parentPID
            && lhs.processObjectIDs == rhs.processObjectIDs
    }
}

/// CoreAudio のプロセスオブジェクト一覧を監視し、出力中アプリを親 GUI アプリへ名寄せするモニタ。
public final class ProcessAudioMonitor: @unchecked Sendable {
    private struct ListenerBlockBox: @unchecked Sendable {
        let block: AudioObjectPropertyListenerBlock
    }

    private struct State: Sendable {
        var sessions: [AudioAppSession] = []
        var isMonitoring = false
        var processListListener: ListenerBlockBox?
        var runningListeners: [AudioObjectID: ListenerBlockBox] = [:]
        var onSessionsChanged: (@Sendable ([AudioAppSession]) -> Void)?
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private let listenerQueue = DispatchQueue(label: "com.audioctrl.process-monitor", qos: .userInitiated)
    private let selfPID = ProcessInfo.processInfo.processIdentifier

    /// 出力中アプリセッション一覧が変化した際に呼ばれるコールバック。
    public var onSessionsChanged: (@Sendable ([AudioAppSession]) -> Void)? {
        get { stateLock.withLock { $0.onSessionsChanged } }
        set { stateLock.withLock { $0.onSessionsChanged = newValue } }
    }

    /// 現在キャッシュされている出力中アプリセッション一覧。
    public var activeSessions: [AudioAppSession] {
        stateLock.withLock { $0.sessions }
    }

    /// モニタを初期化し、初回スキャンを行う。
    public init() {
        _ = refreshSessions()
    }

    deinit {
        stopMonitoring()
    }

    /// `kAudioHardwarePropertyProcessObjectList` および各プロセスの出力状態監視を開始する。
    public func startMonitoring() {
        let shouldRegister = stateLock.withLock { state -> Bool in
            if state.isMonitoring { return false }
            state.isMonitoring = true
            return true
        }
        guard shouldRegister else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleProcessListChanged()
        }

        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
        if status == noErr {
            let box = ListenerBlockBox(block: block)
            stateLock.withLock { $0.processListListener = box }
        } else {
            stateLock.withLock { $0.isMonitoring = false }
        }

        handleProcessListChanged()
    }

    /// すべての CoreAudio プロセス監視リスナーを解除する。
    public func stopMonitoring() {
        let (listBox, runningBoxes) = stateLock.withLock { state -> (
            ListenerBlockBox?,
            [AudioObjectID: ListenerBlockBox]
        ) in
            guard state.isMonitoring else { return (nil, [:]) }
            state.isMonitoring = false
            let list = state.processListListener
            let running = state.runningListeners
            state.processListListener = nil
            state.runningListeners.removeAll()
            return (list, running)
        }

        if let listBox {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyProcessObjectList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                listenerQueue,
                listBox.block
            )
        }

        var runningAddress = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for (objectID, box) in runningBoxes {
            AudioObjectRemovePropertyListenerBlock(objectID, &runningAddress, listenerQueue, box.block)
        }
    }

    /// 出力中アプリセッションを再収集し、キャッシュを更新して返す。
    @discardableResult
    public func refreshSessions() -> [AudioAppSession] {
        let objectIDs = Self.readProcessObjectList()
        let collected = collectSessions(from: objectIDs)
        stateLock.withLock { $0.sessions = collected }
        return collected
    }

    /// 自プロセスに対応する CoreAudio プロセスオブジェクト ID を返す。
    public func selfProcessObjectID() -> AudioObjectID? {
        for objectID in Self.readProcessObjectList() {
            if Self.readProcessPID(objectID: objectID) == selfPID {
                return objectID
            }
        }
        return nil
    }

    // MARK: - リスナー管理

    private func handleProcessListChanged() {
        let objectIDs = Self.readProcessObjectList()
        syncRunningOutputListeners(for: objectIDs)
        notifyIfSessionsChanged(from: objectIDs)
    }

    private func handleRunningOutputChanged() {
        let objectIDs = Self.readProcessObjectList()
        notifyIfSessionsChanged(from: objectIDs)
    }

    private func notifyIfSessionsChanged(from objectIDs: [AudioObjectID]) {
        let updated = collectSessions(from: objectIDs)
        let callback: (@Sendable ([AudioAppSession]) -> Void)? = stateLock.withLock { state in
            guard state.sessions != updated else { return nil }
            state.sessions = updated
            return state.onSessionsChanged
        }
        callback?(updated)
    }

    private func syncRunningOutputListeners(for currentObjectIDs: [AudioObjectID]) {
        let isMonitoring = stateLock.withLock { $0.isMonitoring }
        guard isMonitoring else { return }

        let currentSet = Set(currentObjectIDs)
        let existingListeners = stateLock.withLock { $0.runningListeners }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        // 消滅したプロセスオブジェクトのリスナーを解除する。
        var removedIDs: [AudioObjectID] = []
        for (objectID, box) in existingListeners where !currentSet.contains(objectID) {
            AudioObjectRemovePropertyListenerBlock(objectID, &address, listenerQueue, box.block)
            removedIDs.append(objectID)
        }
        if !removedIDs.isEmpty {
            let idsToRemove = removedIDs
            stateLock.withLock { state in
                for id in idsToRemove {
                    state.runningListeners.removeValue(forKey: id)
                }
            }
        }

        // 新規プロセスオブジェクトへリスナーを登録する。
        var addedListeners: [AudioObjectID: ListenerBlockBox] = [:]
        for objectID in currentObjectIDs where existingListeners[objectID] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleRunningOutputChanged()
            }
            if AudioObjectAddPropertyListenerBlock(objectID, &address, listenerQueue, block) == noErr {
                addedListeners[objectID] = ListenerBlockBox(block: block)
            }
        }
        if !addedListeners.isEmpty {
            let listenersToAdd = addedListeners
            stateLock.withLock { state in
                guard state.isMonitoring else { return }
                for (id, box) in listenersToAdd {
                    state.runningListeners[id] = box
                }
            }
        }
    }

    // MARK: - セッション名寄せ

    private func collectSessions(from objectIDs: [AudioObjectID]) -> [AudioAppSession] {
        struct Builder {
            let id: String
            let displayName: String
            let bundleID: String?
            let parentPID: Int32
            let icon: NSImage?
            var processObjectIDs: [AudioObjectID]
        }

        var grouped: [String: Builder] = [:]

        for objectID in objectIDs {
            guard Self.isRunningOutput(objectID: objectID) else { continue }
            guard let pid = Self.readProcessPID(objectID: objectID),
                  pid > 0,
                  pid != selfPID else {
                continue
            }

            let processBundleID = Self.readProcessBundleID(objectID: objectID)
            let parentApp = Self.resolveParentGUIApplication(startingFrom: pid)

            let resolvedPID: Int32
            let resolvedBundleID: String?
            let resolvedName: String
            let resolvedIcon: NSImage?

            if let parentApp {
                resolvedPID = parentApp.processIdentifier
                resolvedBundleID = parentApp.bundleIdentifier ?? processBundleID
                resolvedName = parentApp.localizedName
                    ?? resolvedBundleID
                    ?? Self.readProcessName(pid: resolvedPID)
                    ?? "PID \(resolvedPID)"
                resolvedIcon = parentApp.icon
            } else {
                resolvedPID = pid
                let directApp = NSRunningApplication(processIdentifier: pid)
                resolvedBundleID = directApp?.bundleIdentifier ?? processBundleID
                resolvedName = directApp?.localizedName
                    ?? Self.readProcessName(pid: pid)
                    ?? resolvedBundleID
                    ?? "PID \(pid)"
                resolvedIcon = directApp?.icon
            }

            let sessionID = resolvedBundleID ?? "pid:\(resolvedPID)"
            if var existing = grouped[sessionID] {
                if !existing.processObjectIDs.contains(objectID) {
                    existing.processObjectIDs.append(objectID)
                    grouped[sessionID] = existing
                }
            } else {
                grouped[sessionID] = Builder(
                    id: sessionID,
                    displayName: resolvedName,
                    bundleID: resolvedBundleID,
                    parentPID: resolvedPID,
                    icon: resolvedIcon,
                    processObjectIDs: [objectID]
                )
            }
        }

        return grouped.values
            .map { builder in
                AudioAppSession(
                    id: builder.id,
                    displayName: builder.displayName,
                    bundleID: builder.bundleID,
                    parentPID: builder.parentPID,
                    processObjectIDs: builder.processObjectIDs.sorted(),
                    icon: builder.icon
                )
            }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    /// `proc_pidinfo(..., PROC_PIDTBSDINFO, ...)` で親プロセスを辿り、`.regular` な GUI アプリへ名寄せする。
    private static func resolveParentGUIApplication(startingFrom pid: Int32) -> NSRunningApplication? {
        var currentPID = pid
        var visited = Set<Int32>()

        for _ in 0..<16 {
            guard currentPID > 1, !visited.contains(currentPID) else { break }
            visited.insert(currentPID)

            if let app = NSRunningApplication(processIdentifier: currentPID),
               app.activationPolicy == .regular {
                return app
            }

            var bsdInfo = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            let bytesReturned = proc_pidinfo(currentPID, PROC_PIDTBSDINFO, 0, &bsdInfo, size)
            guard bytesReturned == size else { break }

            let parentPID = Int32(bsdInfo.pbi_ppid)
            guard parentPID > 1, parentPID != currentPID else { break }
            currentPID = parentPID
        }

        return nil
    }

    private static func readProcessName(pid: Int32) -> String? {
        var bsdInfo = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let bytesReturned = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, size)
        guard bytesReturned == size else { return nil }

        let name = withUnsafePointer(to: bsdInfo.pbi_name) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { cStr in
                String(cString: cStr)
            }
        }
        return name.isEmpty ? nil : name
    }

    // MARK: - CoreAudio プロセスプロパティ読み取り

    private static func readProcessObjectList() -> [AudioObjectID] {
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
        var result = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &result
        ) == noErr else {
            return []
        }
        return result
    }

    private static func isRunningOutput(objectID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value) == noErr else {
            return false
        }
        return value != 0
    }

    private static func readProcessPID(objectID: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var dataSize = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &pid) == noErr else {
            return nil
        }
        return pid
    }

    private static func readProcessBundleID(objectID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value) == noErr,
              let cfString = value?.takeRetainedValue() else {
            return nil
        }
        let str = cfString as String
        return str.isEmpty ? nil : str
    }
}
