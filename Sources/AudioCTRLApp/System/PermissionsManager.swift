import AppKit
import ApplicationServices
import Foundation
import ServiceManagement

/// アクセシビリティ権限・システムオーディオ録音権限・ログイン時自動起動を管理するヘルパー。
public enum PermissionsManager {
    private static let accessibilityPromptOptionKey = "AXTrustedCheckOptionPrompt"
    private static let accessibilitySettingsURLString =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    private static let audioCaptureSettingsURLString =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"

    // MARK: - Accessibility

    /// 現在このプロセスにアクセシビリティ権限が付与されているか確認する。
    public static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// システムのアクセシビリティ権限許可プロンプトを表示して権限状態を確認する。
    ///
    /// - Returns: 既に権限が付与されている場合は `true`。
    @MainActor
    @discardableResult
    public static func requestAccessibilityPermission() -> Bool {
        let options = [accessibilityPromptOptionKey as CFString: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// システム設定の「プライバシーとセキュリティ ＞ アクセシビリティ」画面を開く。
    ///
    /// - Returns: URL を開く要求が成功した場合は `true`。
    @MainActor
    @discardableResult
    public static func openAccessibilitySettings() -> Bool {
        guard let url = URL(string: accessibilitySettingsURLString) else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    // MARK: - System Audio Capture

    /// システム設定の「プライバシーとセキュリティ ＞ 画面収録とシステムオーディオ録音」画面を開く。
    ///
    /// - Returns: URL を開く要求が成功した場合は `true`。
    @MainActor
    @discardableResult
    public static func openAudioCaptureSettings() -> Bool {
        guard let url = URL(string: audioCaptureSettingsURLString) else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    // MARK: - Launch at Login

    /// ログイン時自動起動が現在有効になっているかどうか。
    public static var isLaunchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// ログイン時自動起動を登録する。
    public static func registerLaunchAtLogin() throws {
        try SMAppService.mainApp.register()
    }

    /// ログイン時自動起動の登録を解除する。
    public static func unregisterLaunchAtLogin() throws {
        try SMAppService.mainApp.unregister()
    }

    /// 指定された状態に合わせてログイン時自動起動を有効化または無効化する。
    public static func setLaunchAtLogin(_ enabled: Bool) throws {
        if enabled {
            if !isLaunchAtLoginEnabled {
                try registerLaunchAtLogin()
            }
        } else {
            if isLaunchAtLoginEnabled {
                try unregisterLaunchAtLogin()
            }
        }
    }
}
