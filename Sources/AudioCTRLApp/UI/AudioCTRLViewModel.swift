import AppKit
import AudioCTRLCore
import Foundation
import Observation

/// 出力先候補となるオーディオデバイスの UI 表示用モデル。
public struct AudioOutputDeviceItem: Identifiable, Sendable, Equatable {
    /// CoreAudio デバイス UID。
    public let id: String
    /// ユーザーに表示するデバイス名。
    public let name: String
    /// 出力チャンネル数。
    public let channelCount: Int

    /// 出力デバイス項目を初期化する。
    public init(id: String, name: String, channelCount: Int) {
        self.id = id
        self.name = name
        self.channelCount = channelCount
    }
}

/// 音声出力中アプリケーションの UI 表示用モデル。
public struct ActiveAppItem: Identifiable {
    /// アプリケーション識別子（bundle ID 等）。
    public let id: String
    /// 表示名。
    public var name: String
    /// アプリアイコン画像。
    public var icon: NSImage?
    /// ウィンドウ位置から推定されたディスプレイ位置。
    public var estimatedSide: DisplaySide?
    /// 手動ルーティング上書き設定。
    public var override: AppRoutingOverride
    /// 最終的に解決された出力先ルーティング。
    public var resolvedRouting: ResolvedRouting
    /// アプリ個別音量（`0.0...1.0`）。
    public var volume: Double
    /// アプリ個別ミュート状態。
    public var isMuted: Bool
    /// 現在実際に音声を出力中かどうか。
    public var isPlaying: Bool
    /// Now Playing のメディアタイトル（曲名・動画タイトル等）。
    public var mediaTitle: String?
    /// Now Playing のサブタイトル（アーティスト名・チャンネル名等）。
    public var mediaSubtitle: String?
    /// Now Playing のアートワーク・サムネイル画像。
    public var artwork: NSImage?

    /// 音声出力中アプリ項目を初期化する。
    public init(
        id: String,
        name: String,
        icon: NSImage? = nil,
        estimatedSide: DisplaySide? = nil,
        override: AppRoutingOverride = .auto,
        resolvedRouting: ResolvedRouting = .stereo,
        volume: Double = 1.0,
        isMuted: Bool = false,
        isPlaying: Bool = true,
        mediaTitle: String? = nil,
        mediaSubtitle: String? = nil,
        artwork: NSImage? = nil
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.estimatedSide = estimatedSide
        self.override = override
        self.resolvedRouting = resolvedRouting
        self.volume = volume
        self.isMuted = isMuted
        self.isPlaying = isPlaying
        self.mediaTitle = mediaTitle
        self.mediaSubtitle = mediaSubtitle
        self.artwork = artwork
    }
}

/// メニューバーポップオーバーおよび設定画面の状態を管理する ViewModel。
@MainActor
@Observable
public final class AudioCTRLViewModel {
    /// 永続化対象となるオーディオ設定。
    public var settings: AudioSettings
    /// バイパス状態（出力制御を停止し標準出力へ通過中かどうか）。
    public var isBypassed: Bool
    /// バイパス中の理由メッセージ。
    public var bypassReason: String?
    /// 現在のキーボード音量操作等の対象。
    public var activeVolumeTarget: VolumeTarget
    /// 1台出力駆動時に現在鳴っているディスプレイ側。
    public var activeOutputSide: DisplaySide
    /// 左スピーカーの出力レベルメーター値（`0.0...1.0`）。
    public var leftMeterLevel: Float
    /// 右スピーカーの出力レベルメーター値（`0.0...1.0`）。
    public var rightMeterLevel: Float
    /// 利用可能なオーディオ出力デバイス一覧。
    public var availableDevices: [AudioOutputDeviceItem]
    /// 現在音声を出力中のアプリケーション一覧。
    public var activeApps: [ActiveAppItem]
    /// 設定・初回セットアップ画面を表示中かどうか。
    public var isShowingSettings: Bool
    /// テスト音再生中のディスプレイ側。
    public var testingSide: DisplaySide?
    /// テスト音再生失敗時のメッセージ。
    public var testToneError: String?
    /// 左右入替直後の視覚フィードバックフラグ。
    public var justSwapped: Bool = false
    /// アクセシビリティ権限が付与されているかどうか。
    public var accessibilityGranted: Bool
    /// システムオーディオ録音権限が付与されているかどうか。
    public var audioCaptureGranted: Bool

    /// 設定変更時に Coordinator へ通知するコールバック。
    public var onSettingsChanged: ((AudioSettings) -> Void)?
    /// 音量・ミュート・バランスのみの変更時に高速反映するため Coordinator へ通知するコールバック。
    public var onAudioParametersChanged: ((AudioSettings) -> Void)?
    /// 指定側のテスト音再生を要求するコールバック。
    public var onTestToneRequested: ((DisplaySide) -> Void)?
    /// 左右ディスプレイ割当の入れ替えを要求するコールバック。
    public var onSwapDisplaysRequested: (() -> Void)?
    /// オーディオデバイス一覧の再取得を要求するコールバック。
    public var onRefreshDevicesRequested: (() -> Void)?
    /// アクセシビリティ権限設定を開くよう要求するコールバック。
    public var onOpenAccessibilitySettings: (() -> Void)?
    /// システムオーディオ録音権限設定を開くよう要求するコールバック。
    public var onOpenAudioCaptureSettings: (() -> Void)?
    /// アクセシビリティ権限プロンプトを直接表示するよう要求するコールバック。
    public var onRequestAccessibilityPermission: (() -> Void)?
    /// 出力先ディスプレイの手動選択を要求するコールバック。
    public var onSelectActiveSide: ((DisplaySide) -> Void)?
    /// ログイン時自動起動の切り替えを要求するコールバック。
    public var onToggleLaunchAtLogin: ((Bool) -> Void)?
    /// アプリケーション終了を要求するコールバック。
    public var onQuitRequested: (() -> Void)?

    /// 既定状態または指定状態で ViewModel を初期化する。
    public init(
        settings: AudioSettings = AudioSettings(),
        isBypassed: Bool = false,
        bypassReason: String? = nil,
        activeVolumeTarget: VolumeTarget = .master,
        activeOutputSide: DisplaySide = .left,
        leftMeterLevel: Float = 0,
        rightMeterLevel: Float = 0,
        availableDevices: [AudioOutputDeviceItem] = [],
        activeApps: [ActiveAppItem] = [],
        isShowingSettings: Bool = false,
        testingSide: DisplaySide? = nil,
        accessibilityGranted: Bool = false,
        audioCaptureGranted: Bool = false
    ) {
        self.settings = settings
        self.isBypassed = isBypassed
        self.bypassReason = bypassReason
        self.activeVolumeTarget = activeVolumeTarget
        self.activeOutputSide = activeOutputSide
        self.leftMeterLevel = leftMeterLevel
        self.rightMeterLevel = rightMeterLevel
        self.availableDevices = availableDevices
        self.activeApps = activeApps
        self.isShowingSettings = isShowingSettings
        self.testingSide = testingSide
        self.accessibilityGranted = accessibilityGranted
        self.audioCaptureGranted = audioCaptureGranted
    }

    /// 動作モードを変更して設定変更を通知する。
    public func setMode(_ mode: OperationMode) {
        guard settings.mode != mode else { return }
        settings.mode = mode
        onSettingsChanged?(settings)
    }

    /// 出力先ディスプレイ側を手動選択して通知する。
    public func setActiveDisplaySide(_ side: DisplaySide) {
        settings.activeDisplaySide = side
        activeOutputSide = side
        onSelectActiveSide?(side)
    }

    /// マスター音量を更新して左右音量も同期させ、設定変更を通知する。
    public func setMasterVolume(_ volume: Double) {
        settings.setSynchronizedVolume(volume)
        onAudioParametersChanged?(settings)
    }

    /// マスターミュートを切り替えて設定変更を通知する。
    public func toggleMasterMute() {
        settings.masterMuted.toggle()
        onAudioParametersChanged?(settings)
    }

    /// 指定側ディスプレイの音量のみを個別更新して設定変更を通知する。
    public func setVolume(_ volume: Double, for side: DisplaySide) {
        settings.setIndividualVolume(volume, for: side)
        onAudioParametersChanged?(settings)
    }

    /// 指定側ディスプレイのミュート状態を切り替えて設定変更を通知する。
    public func toggleMute(for side: DisplaySide) {
        switch side {
        case .left:
            settings.leftMuted.toggle()
        case .right:
            settings.rightMuted.toggle()
        }
        onAudioParametersChanged?(settings)
    }

    /// アプリごとのルーティング上書き設定を更新する。
    public func setAppOverride(_ override: AppRoutingOverride, for appID: String) {
        settings.appOverrides[appID] = override
        if let index = activeApps.firstIndex(where: { $0.id == appID }) {
            activeApps[index].override = override
        }
        onSettingsChanged?(settings)
    }

    /// アプリごとの個別音量を更新する。
    public func setAppVolume(_ volume: Double, for appID: String) {
        let clamped = clampUnit(volume)
        settings.appVolumes[appID] = clamped
        if let index = activeApps.firstIndex(where: { $0.id == appID }) {
            activeApps[index].volume = clamped
        }
        onSettingsChanged?(settings)
    }

    /// アプリごとの個別ミュート状態を切り替える。
    public func toggleAppMute(for appID: String) {
        let nextMuted = !(settings.appMuted[appID] ?? false)
        settings.appMuted[appID] = nextMuted
        if let index = activeApps.firstIndex(where: { $0.id == appID }) {
            activeApps[index].isMuted = nextMuted
        }
        onSettingsChanged?(settings)
    }

    /// 指定側ディスプレイに割り当てる出力デバイス UID を更新する。
    public func setDeviceUID(_ uid: String?, for side: DisplaySide) {
        switch side {
        case .left:
            settings.leftDeviceUID = uid
        case .right:
            settings.rightDeviceUID = uid
        }
        onSettingsChanged?(settings)
    }

    /// ステレオ幅（Crossfeed）を更新する。
    public func setStereoWidth(_ width: Double) {
        settings.stereoWidth = clampUnit(width)
        onSettingsChanged?(settings)
    }

    /// 左右バランスを更新する（`-1.0...1.0`）。
    public func setBalance(_ balance: Double) {
        settings.balance = min(max(balance, -1.0), 1.0)
        onAudioParametersChanged?(settings)
    }

    /// 指定側ディスプレイの遅延補正時間 [ms] を更新する（`0.0...50.0`）。
    public func setDelayMs(_ delayMs: Double, for side: DisplaySide) {
        let clamped = min(max(delayMs, 0.0), 50.0)
        switch side {
        case .left:
            settings.leftDelayMs = clamped
        case .right:
            settings.rightDelayMs = clamped
        }
        onSettingsChanged?(settings)
    }

    /// システム効果音（スクリーンショット・通知音等）をディスプレイ出力へルーティングするかどうかを更新する。
    public func setRouteSystemSounds(_ enabled: Bool) {
        settings.routeSystemSounds = enabled
        onSettingsChanged?(settings)
    }

    /// ログイン時自動起動設定を更新してコールバックへ通知する。
    public func setLaunchAtLogin(_ enabled: Bool) {
        settings.launchAtLogin = enabled
        onSettingsChanged?(settings)
        onToggleLaunchAtLogin?(enabled)
    }

    /// 指定側ディスプレイに割り当てられたデバイス表示名を返す。
    public func deviceDisplayName(for side: DisplaySide) -> String {
        let uid = side == .left ? settings.leftDeviceUID : settings.rightDeviceUID
        guard let uid, let match = availableDevices.first(where: { $0.id == uid }) else {
            return "Unassigned"
        }
        return match.name
    }

    private func clampUnit(_ value: Double) -> Double {
        min(max(value, 0.0), 1.0)
    }
}
