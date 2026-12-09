import AppKit
import ApplicationServices
import AudioCTRLCore
import CoreGraphics
import Foundation

/// ウィンドウ位置・ディスプレイ構成の追跡結果を保持する不変スナップショット。
public struct WindowTrackingSnapshot: Sendable, Equatable {
    /// 左右ディスプレイの画面座標領域（2台未満の場合は `nil`）。
    public var displayBounds: DisplayBounds?
    /// 現在最前面にあるアプリケーションのプロセス ID。
    public var frontmostPID: Int32?
    /// アプリケーション PID ごとの解決済み出力ルーティング先。
    public var appRoutings: [Int32: ResolvedRouting]
    /// アプリケーション PID ごとにウィンドウが存在するディスプレイ側の集合。
    public var appWindowSides: [Int32: Set<DisplaySide>]
    /// キーボード音量キーの操作対象。
    public var volumeTarget: VolumeTarget

    /// 追跡結果のスナップショットを初期化する。
    public init(
        displayBounds: DisplayBounds? = nil,
        frontmostPID: Int32? = nil,
        appRoutings: [Int32: ResolvedRouting] = [:],
        appWindowSides: [Int32: Set<DisplaySide>] = [:],
        volumeTarget: VolumeTarget = .master
    ) {
        self.displayBounds = displayBounds
        self.frontmostPID = frontmostPID
        self.appRoutings = appRoutings
        self.appWindowSides = appWindowSides
        self.volumeTarget = volumeTarget
    }
}

/// 画面構成・前面アプリ・ウィンドウ位置を監視し、各アプリのルーティングと音量対象を算出するトラッカー。
@MainActor
public final class WindowDisplayTracker {
    /// 現在の動作モード。
    public var mode: OperationMode {
        didSet {
            if mode != oldValue {
                refresh()
            }
        }
    }

    /// 左右ディスプレイの割り当てを入れ替えるかどうか。
    public var swapDisplays: Bool {
        didSet {
            if swapDisplays != oldValue {
                updateDisplayBounds()
                refresh()
            }
        }
    }

    /// アプリごとのルーティング手動上書き設定（キーは Bundle Identifier）。
    public var appOverrides: [String: AppRoutingOverride] {
        didSet {
            if appOverrides != oldValue {
                refresh()
            }
        }
    }

    /// 最新の追跡結果スナップショット。
    public private(set) var currentSnapshot: WindowTrackingSnapshot

    /// 追跡結果に変化が生じた際に呼び出されるコールバック。
    public var onSnapshotChange: (@MainActor (WindowTrackingSnapshot) -> Void)?

    private var displayBounds: DisplayBounds?
    private var screenObserver: NSObjectProtocol?
    private var workspaceObserver: NSObjectProtocol?
    private var pollingTask: Task<Void, Never>?
    private var isRunning = false

    /// ウィンドウ移動を追従するためのポーリング間隔（0.4秒）。
    private static let pollingInterval: Duration = .milliseconds(400)

    /// トラッカーを初期化する。
    ///
    /// - Parameters:
    ///   - mode: 初期動作モード（既定値: `.stereo`）。
    ///   - swapDisplays: 左右ディスプレイを入れ替えるかどうか（既定値: `false`）。
    ///   - appOverrides: アプリ別ルーティング上書き設定（既定値: 空辞書）。
    ///   - onSnapshotChange: 状態変化時のコールバック。
    public init(
        mode: OperationMode = .stereo,
        swapDisplays: Bool = false,
        appOverrides: [String: AppRoutingOverride] = [:],
        onSnapshotChange: (@MainActor (WindowTrackingSnapshot) -> Void)? = nil
    ) {
        self.mode = mode
        self.swapDisplays = swapDisplays
        self.appOverrides = appOverrides
        self.onSnapshotChange = onSnapshotChange
        self.currentSnapshot = WindowTrackingSnapshot()
    }

    isolated deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
        pollingTask?.cancel()
    }

    /// ディスプレイ構成・アプリ切り替え・ウィンドウ移動の監視を開始する。
    public func start() {
        guard !isRunning else { return }
        isRunning = true

        updateDisplayBounds()
        registerObservers()
        startPolling()
        refresh()
    }

    /// 各種監視とポーリングタイマーを停止する。
    public func stop() {
        guard isRunning else { return }
        isRunning = false

        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
        pollingTask?.cancel()
        pollingTask = nil
    }

    /// 設定値を一括更新し、必要な再評価を1回だけ実行する。
    public func updateConfiguration(
        mode: OperationMode,
        swapDisplays: Bool,
        appOverrides: [String: AppRoutingOverride]
    ) {
        let displaysChanged = self.swapDisplays != swapDisplays
        self.mode = mode
        self.swapDisplays = swapDisplays
        self.appOverrides = appOverrides
        if displaysChanged {
            updateDisplayBounds()
        }
        refresh()
    }

    /// 現在の画面・ウィンドウ状態を再評価し、変化があればコールバックを通知する。
    public func refresh() {
        let windowsByPID = collectWindowsByPID()
        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let frontmostPID = frontmostApp?.processIdentifier

        // アクセシビリティ権限がある場合、最前面アプリのフォーカスウィンドウ位置を最優先として先頭へ補完する。
        var mergedWindowsByPID = windowsByPID
        if let frontmostPID, let focusedBounds = focusedWindowBounds(for: frontmostPID) {
            let focusedInfo = WindowInfo(
                ownerPID: frontmostPID,
                bounds: focusedBounds,
                isOnScreen: true,
                layer: 0,
                isMinimized: false
            )
            var existing = mergedWindowsByPID[frontmostPID] ?? []
            existing.insert(focusedInfo, at: 0)
            mergedWindowsByPID[frontmostPID] = existing
        }

        // ウィンドウを持つ全アプリおよび最前面アプリのルーティングを解決する。
        var targetPIDs = Set(mergedWindowsByPID.keys)
        if let frontmostPID {
            targetPIDs.insert(frontmostPID)
        }

        var appRoutings: [Int32: ResolvedRouting] = [:]
        appRoutings.reserveCapacity(targetPIDs.count)
        var appWindowSides: [Int32: Set<DisplaySide>] = [:]
        appWindowSides.reserveCapacity(targetPIDs.count)

        let bundleIDMap = runningBundleIdentifiers(for: targetPIDs)

        for pid in targetPIDs {
            if mode == .stereo {
                appRoutings[pid] = .stereo
                appWindowSides[pid] = [.left, .right]
                continue
            }
            let override = bundleIDMap[pid].flatMap { appOverrides[$0] } ?? .auto
            let appWindows = mergedWindowsByPID[pid] ?? []
            appRoutings[pid] = WindowRoutingEngine.resolveRouting(
                windows: appWindows,
                displayBounds: displayBounds,
                override: override
            )
            appWindowSides[pid] = WindowRoutingEngine.resolveDisplaySides(
                windows: appWindows,
                displayBounds: displayBounds,
                override: override
            )
        }

        let activeWindows = frontmostPID.flatMap { mergedWindowsByPID[$0] } ?? []
        let volumeTarget = WindowRoutingEngine.resolveVolumeTarget(
            mode: mode,
            activeAppWindows: activeWindows,
            displayBounds: displayBounds
        )

        let newSnapshot = WindowTrackingSnapshot(
            displayBounds: displayBounds,
            frontmostPID: frontmostPID,
            appRoutings: appRoutings,
            appWindowSides: appWindowSides,
            volumeTarget: volumeTarget
        )

        if newSnapshot != currentSnapshot {
            currentSnapshot = newSnapshot
            onSnapshotChange?(newSnapshot)
        }
    }

    // MARK: - Private Helpers

    /// `NSScreen.screens` から左右ディスプレイ領域を更新する。
    private func updateDisplayBounds() {
        let screens = NSScreen.screens
        // CGWindow / AX 座標系はプライマリ画面の左上原点・下向き +Y であるため、Cocoa 座標系（左下原点・上向き +Y）から変換する。
        let primaryHeight = screens.first?.frame.height ?? 0
        let quartzRects: [CGRect] = screens.map { screen in
            let frame = screen.frame
            return CGRect(
                x: frame.origin.x,
                y: primaryHeight - (frame.origin.y + frame.height),
                width: frame.width,
                height: frame.height
            )
        }
        displayBounds = DisplayGeometryManager.resolveDisplayBounds(
            from: quartzRects,
            swapDisplays: swapDisplays
        )
    }

    /// 画面構成変更とアクティブアプリ変更の通知を購読する。
    private func registerObservers() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.updateDisplayBounds()
                self.refresh()
            }
        }

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.refresh()
            }
        }
    }

    /// ウィンドウのドラッグ移動等を追従するための軽量タイマーを開始する。
    private func startPolling() {
        pollingTask?.cancel()
        pollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollingInterval)
                guard !Task.isCancelled, let self, self.isRunning else { break }
                self.refresh()
            }
        }
    }

    /// `CGWindowListCopyWindowInfo` から前面順のウィンドウ一覧を取得し、PID ごとに分類する。
    private func collectWindowsByPID() -> [Int32: [WindowInfo]] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }

        var result: [Int32: [WindowInfo]] = [:]
        for entry in rawList {
            guard let pidNumber = entry[kCGWindowOwnerPID as String] as? NSNumber else {
                continue
            }
            let pid = pidNumber.int32Value

            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }

            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? true
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0

            let info = WindowInfo(
                ownerPID: pid,
                bounds: bounds,
                isOnScreen: isOnScreen,
                layer: layer,
                isMinimized: false
            )
            result[pid, default: []].append(info)
        }
        return result
    }

    /// アクセシビリティ許可がある場合、指定 PID のフォーカスウィンドウの画面座標矩形を取得する。
    private func focusedWindowBounds(for pid: Int32) -> CGRect? {
        guard AXIsProcessTrusted() else {
            return nil
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.1)
        var focusedWindowValue: CFTypeRef?
        let focusError = AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &focusedWindowValue
        )
        guard focusError == .success, let focusedWindowValue else {
            return nil
        }

        // CoreFoundation の型 ID を検証してから AXUIElement として扱う。
        guard CFGetTypeID(focusedWindowValue) == AXUIElementGetTypeID() else {
            return nil
        }
        let windowElement = unsafeDowncast(focusedWindowValue as AnyObject, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(windowElement, 0.1)

        var positionValue: CFTypeRef?
        let posError = AXUIElementCopyAttributeValue(
            windowElement,
            kAXPositionAttribute as CFString,
            &positionValue
        )
        guard posError == .success, let positionValue, CFGetTypeID(positionValue) == AXValueGetTypeID() else {
            return nil
        }
        let posAXValue = unsafeDowncast(positionValue as AnyObject, to: AXValue.self)
        var origin = CGPoint.zero
        guard AXValueGetValue(posAXValue, .cgPoint, &origin) else {
            return nil
        }

        var sizeValue: CFTypeRef?
        let sizeError = AXUIElementCopyAttributeValue(
            windowElement,
            kAXSizeAttribute as CFString,
            &sizeValue
        )
        guard sizeError == .success, let sizeValue, CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
            return nil
        }
        let sizeAXValue = unsafeDowncast(sizeValue as AnyObject, to: AXValue.self)
        var size = CGSize.zero
        guard AXValueGetValue(sizeAXValue, .cgSize, &size) else {
            return nil
        }

        return CGRect(origin: origin, size: size)
    }

    /// 指定された PID 群に対応する Bundle Identifier を取得する。
    private func runningBundleIdentifiers(for pids: Set<Int32>) -> [Int32: String] {
        var map: [Int32: String] = [:]
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            if pids.contains(pid), let bundleID = app.bundleIdentifier {
                map[pid] = bundleID
            }
        }
        return map
    }
}
