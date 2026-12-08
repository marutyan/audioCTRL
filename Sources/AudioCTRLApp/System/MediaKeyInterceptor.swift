import AppKit
import CoreGraphics
import Foundation
import os

/// 横取りしたメディアキー操作の種類。
public enum MediaKeyAction: Sendable, Equatable {
    /// 音量アップ（F12）。`fine` が `true` の場合は 1/4 ステップ。
    case volumeUp(fine: Bool)
    /// 音量ダウン（F11）。`fine` が `true` の場合は 1/4 ステップ。
    case volumeDown(fine: Bool)
    /// ミュート切り替え（F10）。
    case muteToggle
}

/// Mac キーボードの音量・ミュートキー入力を `CGEventTap` で横取りするインターセプタ。
public final class MediaKeyInterceptor: @unchecked Sendable {
    private struct UncheckedBox<Value>: @unchecked Sendable {
        let value: Value
    }

    private struct State: Sendable {
        var isBypassed: Bool = false
        var onAction: (@Sendable (MediaKeyAction) -> Void)?
        var eventTap: UncheckedBox<CFMachPort>?
        var runLoopSource: UncheckedBox<CFRunLoopSource>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// イベントタップが現在有効に稼働しているかどうか。
    public var isRunning: Bool {
        state.withLock { $0.eventTap != nil }
    }

    /// `true` の場合、メディアキーイベントを消費せずシステムへそのまま透過する。
    public var isBypassed: Bool {
        get { state.withLock { $0.isBypassed } }
        set { state.withLock { $0.isBypassed = newValue } }
    }

    /// メディアキーが押下された際に呼び出されるコールバック。
    public var onAction: (@Sendable (MediaKeyAction) -> Void)? {
        get { state.withLock { $0.onAction } }
        set { state.withLock { $0.onAction = newValue } }
    }

    // NX_SYSDEFINED (14) およびシステム定義メディアキー定数。
    private static let nxSysDefinedEventType = CGEventType(rawValue: 14)!
    private static let auxControlButtonsSubtype: Int16 = 8
    private static let keyTypeSoundUp = 0
    private static let keyTypeSoundDown = 1
    private static let keyTypeMute = 7
    private static let keyStateDown = 0x0A
    private static let keyStateUp = 0x0B

    /// インターセプタを初期化する。
    ///
    /// - Parameters:
    ///   - isBypassed: 初期バイパス状態（既定値: `false`）。
    ///   - onAction: メディアキー押下時のコールバック。
    public init(
        isBypassed: Bool = false,
        onAction: (@Sendable (MediaKeyAction) -> Void)? = nil
    ) {
        state.withLock {
            $0.isBypassed = isBypassed
            $0.onAction = onAction
        }
    }

    deinit {
        stop()
    }

    /// イベントタップを作成してメイン RunLoop へ登録し、監視を開始する。
    ///
    /// - Returns: タップの作成と有効化に成功した場合は `true`（権限不足等で失敗した場合は `false`）。
    @discardableResult
    public func start() -> Bool {
        let alreadyStarted = state.withLock { $0.eventTap != nil }
        if alreadyStarted {
            return true
        }

        let eventMask = CGEventMask(1 << Self.nxSysDefinedEventType.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: mediaKeyEventTapCallback,
            userInfo: userInfo
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        let boxedTap = UncheckedBox(value: tap)
        let boxedSource = UncheckedBox(value: source)
        state.withLock {
            $0.eventTap = boxedTap
            $0.runLoopSource = boxedSource
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    /// イベントタップを停止し、RunLoop から登録を解除する。
    public func stop() {
        let (tapBox, sourceBox) = state.withLock { state -> (UncheckedBox<CFMachPort>?, UncheckedBox<CFRunLoopSource>?) in
            let currentTap = state.eventTap
            let currentSource = state.runLoopSource
            state.eventTap = nil
            state.runLoopSource = nil
            return (currentTap, currentSource)
        }

        if let tap = tapBox?.value {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = sourceBox?.value {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    /// `CGEventTap` コールバックからイベントを処理する。
    fileprivate func handleEvent(
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        // タイムアウトやユーザー入力でシステムにより無効化された場合は自動再有効化する。
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let tapBox = state.withLock { $0.eventTap }
            if let tap = tapBox?.value {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == Self.nxSysDefinedEventType else {
            return Unmanaged.passUnretained(event)
        }

        let (bypassed, actionHandler) = state.withLock { ($0.isBypassed, $0.onAction) }
        if bypassed {
            return Unmanaged.passUnretained(event)
        }

        guard let parsed = parseMediaKeyEvent(event) else {
            return Unmanaged.passUnretained(event)
        }

        if parsed.isKeyDown {
            // ミュートトグルはキーリピートによる連続反転を防ぐ。
            if parsed.action != .muteToggle || !parsed.isRepeat {
                if let actionHandler {
                    let action = parsed.action
                    DispatchQueue.main.async {
                        actionHandler(action)
                    }
                }
            }
        }

        // 対象メディアキーの押下・離上イベントを消費してシステム既定の音量変更を抑止する。
        return nil
    }

    /// `NX_SYSDEFINED` イベントからメディアキー種別と押下状態を解析する。
    private func parseMediaKeyEvent(
        _ cgEvent: CGEvent
    ) -> (action: MediaKeyAction, isKeyDown: Bool, isRepeat: Bool)? {
        guard let nsEvent = NSEvent(cgEvent: cgEvent),
              nsEvent.type == .systemDefined,
              nsEvent.subtype.rawValue == Self.auxControlButtonsSubtype else {
            return nil
        }

        let data1 = nsEvent.data1
        let keyCode = (data1 & 0xFFFF_0000) >> 16
        let keyFlags = data1 & 0x0000_FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        let isRepeat = (keyFlags & 0x1) != 0

        let isKeyDown: Bool
        switch keyState {
        case Self.keyStateDown:
            isKeyDown = true
        case Self.keyStateUp:
            isKeyDown = false
        default:
            return nil
        }

        let isFine = nsEvent.modifierFlags.contains([.option, .shift])

        let action: MediaKeyAction
        switch keyCode {
        case Self.keyTypeSoundUp:
            action = .volumeUp(fine: isFine)
        case Self.keyTypeSoundDown:
            action = .volumeDown(fine: isFine)
        case Self.keyTypeMute:
            action = .muteToggle
        default:
            return nil
        }

        return (action: action, isKeyDown: isKeyDown, isRepeat: isRepeat)
    }
}

/// `CGEvent.tapCreate` に渡す C 互換コールバック関数。
private func mediaKeyEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let interceptor = Unmanaged<MediaKeyInterceptor>.fromOpaque(userInfo).takeUnretainedValue()
    return interceptor.handleEvent(type: type, event: event)
}
