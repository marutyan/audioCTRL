import Foundation

/// オーディオルーティングの動作モード。
public enum OperationMode: String, Codable, Sendable, Equatable {
    /// 左右ディスプレイをステレオの L / R として鳴らす通常モード。
    case stereo
    /// アクティブなウィンドウの位置に応じて出力先ディスプレイを切り替えるモード。
    case windowFollow
}

/// 物理ディスプレイの左右を表す識別子。
public enum DisplaySide: String, Codable, Sendable, Equatable {
    /// 左側のディスプレイ。
    case left
    /// 右側のディスプレイ。
    case right
}

/// アプリケーション単位のルーティング手動上書き設定。
public enum AppRoutingOverride: String, Codable, Sendable, Equatable {
    /// ウィンドウ位置に基づく自動判定を行う。
    case auto
    /// 常に左ディスプレイのみへステレオ出力する。
    case left
    /// 常に右ディスプレイのみへステレオ出力する。
    case right
    /// 常に両ディスプレイへステレオ出力する。
    case both
}

/// 最終的に解決された出力ルーティング先。
public enum ResolvedRouting: Sendable, Equatable {
    /// 左ディスプレイのみにステレオ出力する。
    case leftOnly
    /// 右ディスプレイのみにステレオ出力する。
    case rightOnly
    /// 左右ディスプレイへステレオ出力する。
    case stereo
}

/// キーボード音量キー等で操作する音量対象。
public enum VolumeTarget: Sendable, Equatable {
    /// マスター音量。
    case master
    /// 左ディスプレイの音量。
    case leftDisplay
    /// 右ディスプレイの音量。
    case rightDisplay
}

/// CoreGraphics に依存しないウィンドウ情報の純粋な値型。
public struct WindowInfo: Sendable, Equatable {
    /// ウィンドウを所有するプロセスの PID。
    public var ownerPID: Int32
    /// 画面座標系におけるウィンドウの矩形領域。
    public var bounds: CGRect
    /// ウィンドウが現在画面上に表示されているかどうか。
    public var isOnScreen: Bool
    /// ウィンドウのレイヤー番号（通常ウィンドウは 0）。
    public var layer: Int
    /// ウィンドウが最小化（Dock 収納）されているかどうか。
    public var isMinimized: Bool

    /// ウィンドウ情報を初期化する。
    public init(
        ownerPID: Int32,
        bounds: CGRect,
        isOnScreen: Bool,
        layer: Int,
        isMinimized: Bool
    ) {
        self.ownerPID = ownerPID
        self.bounds = bounds
        self.isOnScreen = isOnScreen
        self.layer = layer
        self.isMinimized = isMinimized
    }

    public static func == (lhs: WindowInfo, rhs: WindowInfo) -> Bool {
        lhs.ownerPID == rhs.ownerPID
            && rectsEqual(lhs.bounds, rhs.bounds)
            && lhs.isOnScreen == rhs.isOnScreen
            && lhs.layer == rhs.layer
            && lhs.isMinimized == rhs.isMinimized
    }
}

/// 左右ディスプレイの画面座標領域を保持する構造体。
public struct DisplayBounds: Sendable, Equatable {
    /// 左側ディスプレイとして扱う領域。
    public var left: CGRect
    /// 右側ディスプレイとして扱う領域。
    public var right: CGRect

    /// 左右ディスプレイ領域を初期化する。
    public init(left: CGRect, right: CGRect) {
        self.left = left
        self.right = right
    }

    public static func == (lhs: DisplayBounds, rhs: DisplayBounds) -> Bool {
        rectsEqual(lhs.left, rhs.left) && rectsEqual(lhs.right, rhs.right)
    }
}

/// CoreGraphics オーバーレイをインポートせずに `CGRect` の同値性を判定する。
private func rectsEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
    lhs.origin.x == rhs.origin.x
        && lhs.origin.y == rhs.origin.y
        && lhs.size.width == rhs.size.width
        && lhs.size.height == rhs.size.height
}

/// アプリケーション全体の設定を保持する永続化可能なモデル。
public struct AudioSettings: Codable, Sendable, Equatable {
    /// 動作モード（既定値: `.stereo`）。
    public var mode: OperationMode
    /// 1台出力時に優先して鳴らすディスプレイ側（既定値: `.left`）。
    public var activeDisplaySide: DisplaySide
    /// 左ディスプレイ用オーディオデバイスの UID。
    public var leftDeviceUID: String?
    /// 右ディスプレイ用オーディオデバイスの UID。
    public var rightDeviceUID: String?
    /// 左右ディスプレイの割り当てを入れ替えるかどうか（既定値: `false`）。
    public var swapDisplays: Bool
    /// ステレオ幅（`0.0...1.0`、既定値: `1.0`）。
    public var stereoWidth: Double
    /// 左右バランス（`-1.0...1.0`、既定値: `0.0`）。
    public var balance: Double
    /// 左ディスプレイの遅延補正時間 [ms]（`0.0...50.0`、既定値: `0.0`）。
    public var leftDelayMs: Double
    /// 右ディスプレイの遅延補正時間 [ms]（`0.0...50.0`、既定値: `0.0`）。
    public var rightDelayMs: Double
    /// マスター音量（`0.0...1.0`、既定値: `0.7`）。
    public var masterVolume: Double
    /// 左ディスプレイ音量（`0.0...1.0`、既定値: `0.7`）。
    public var leftVolume: Double
    /// 右ディスプレイ音量（`0.0...1.0`、既定値: `0.7`）。
    public var rightVolume: Double
    /// マスターミュート状態（既定値: `false`）。
    public var masterMuted: Bool
    /// 左ディスプレイミュート状態（既定値: `false`）。
    public var leftMuted: Bool
    /// 右ディスプレイミュート状態（既定値: `false`）。
    public var rightMuted: Bool
    /// アプリごとのルーティング上書き設定（キーは bundleID 等）。
    public var appOverrides: [String: AppRoutingOverride]
    /// アプリごとの音量設定（キーは bundleID 等）。
    public var appVolumes: [String: Double]
    /// アプリごとのミュート状態（キーは bundleID 等）。
    public var appMuted: [String: Bool]
    /// ログイン時に自動起動するかどうか（既定値: `false`）。
    public var launchAtLogin: Bool
    /// システム効果音を出力先デバイスへルーティングするかどうか（既定値: `true`）。
    public var routeSystemSounds: Bool

    /// 既定値付きで設定を初期化する。
    public init(
        mode: OperationMode = .stereo,
        activeDisplaySide: DisplaySide = .left,
        leftDeviceUID: String? = nil,
        rightDeviceUID: String? = nil,
        swapDisplays: Bool = false,
        stereoWidth: Double = 1.0,
        balance: Double = 0.0,
        leftDelayMs: Double = 0.0,
        rightDelayMs: Double = 0.0,
        masterVolume: Double = 0.7,
        leftVolume: Double = 0.7,
        rightVolume: Double = 0.7,
        masterMuted: Bool = false,
        leftMuted: Bool = false,
        rightMuted: Bool = false,
        appOverrides: [String: AppRoutingOverride] = [:],
        appVolumes: [String: Double] = [:],
        appMuted: [String: Bool] = [:],
        launchAtLogin: Bool = false,
        routeSystemSounds: Bool = true
    ) {
        self.mode = mode
        self.activeDisplaySide = activeDisplaySide
        self.leftDeviceUID = leftDeviceUID
        self.rightDeviceUID = rightDeviceUID
        self.swapDisplays = swapDisplays
        self.stereoWidth = stereoWidth
        self.balance = balance
        self.leftDelayMs = leftDelayMs
        self.rightDelayMs = rightDelayMs
        self.masterVolume = masterVolume
        self.leftVolume = leftVolume
        self.rightVolume = rightVolume
        self.masterMuted = masterMuted
        self.leftMuted = leftMuted
        self.rightMuted = rightMuted
        self.appOverrides = appOverrides
        self.appVolumes = appVolumes
        self.appMuted = appMuted
        self.launchAtLogin = launchAtLogin
        self.routeSystemSounds = routeSystemSounds
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case activeDisplaySide
        case leftDeviceUID
        case rightDeviceUID
        case swapDisplays
        case stereoWidth
        case balance
        case leftDelayMs
        case rightDelayMs
        case masterVolume
        case leftVolume
        case rightVolume
        case masterMuted
        case leftMuted
        case rightMuted
        case appOverrides
        case appVolumes
        case appMuted
        case launchAtLogin
        case routeSystemSounds
    }

    /// 欠損キーを既定値へフォールバックしてデコードする。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AudioSettings()
        self.mode = try container.decodeIfPresent(OperationMode.self, forKey: .mode) ?? defaults.mode
        self.activeDisplaySide = try container.decodeIfPresent(DisplaySide.self, forKey: .activeDisplaySide) ?? defaults.activeDisplaySide
        self.leftDeviceUID = try container.decodeIfPresent(String.self, forKey: .leftDeviceUID)
        self.rightDeviceUID = try container.decodeIfPresent(String.self, forKey: .rightDeviceUID)
        self.swapDisplays = try container.decodeIfPresent(Bool.self, forKey: .swapDisplays) ?? defaults.swapDisplays
        self.stereoWidth = try container.decodeIfPresent(Double.self, forKey: .stereoWidth) ?? defaults.stereoWidth
        self.balance = try container.decodeIfPresent(Double.self, forKey: .balance) ?? defaults.balance
        self.leftDelayMs = try container.decodeIfPresent(Double.self, forKey: .leftDelayMs) ?? defaults.leftDelayMs
        self.rightDelayMs = try container.decodeIfPresent(Double.self, forKey: .rightDelayMs) ?? defaults.rightDelayMs
        self.masterVolume = try container.decodeIfPresent(Double.self, forKey: .masterVolume) ?? defaults.masterVolume
        self.leftVolume = try container.decodeIfPresent(Double.self, forKey: .leftVolume) ?? defaults.leftVolume
        self.rightVolume = try container.decodeIfPresent(Double.self, forKey: .rightVolume) ?? defaults.rightVolume
        self.masterMuted = try container.decodeIfPresent(Bool.self, forKey: .masterMuted) ?? defaults.masterMuted
        self.leftMuted = try container.decodeIfPresent(Bool.self, forKey: .leftMuted) ?? defaults.leftMuted
        self.rightMuted = try container.decodeIfPresent(Bool.self, forKey: .rightMuted) ?? defaults.rightMuted
        self.appOverrides = try container.decodeIfPresent([String: AppRoutingOverride].self, forKey: .appOverrides) ?? defaults.appOverrides
        self.appVolumes = try container.decodeIfPresent([String: Double].self, forKey: .appVolumes) ?? defaults.appVolumes
        self.appMuted = try container.decodeIfPresent([String: Bool].self, forKey: .appMuted) ?? defaults.appMuted
        self.launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin
        self.routeSystemSounds = try container.decodeIfPresent(Bool.self, forKey: .routeSystemSounds) ?? defaults.routeSystemSounds
    }

    /// マスター・左・右の音量を同じ値（`0.0...1.0`）へ同期更新する。
    public mutating func setSynchronizedVolume(_ volume: Double) {
        let clamped = Self.clampUnit(volume)
        masterVolume = clamped
        leftVolume = clamped
        rightVolume = clamped
    }

    /// UI で指定された片側ディスプレイの音量のみを個別更新する（`0.0...1.0`）。
    public mutating func setIndividualVolume(_ volume: Double, for side: DisplaySide) {
        let clamped = Self.clampUnit(volume)
        switch side {
        case .left:
            leftVolume = clamped
        case .right:
            rightVolume = clamped
        }
    }

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(max(value, 0.0), 1.0)
    }
}
