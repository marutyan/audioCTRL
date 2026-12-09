import Foundation

/// ウィンドウ位置とアプリ別上書き設定に基づいてルーティング先と音量操作対象を決定するエンジン。
public enum WindowRoutingEngine {
    /// 指定された条件からアプリの最終的な出力ルーティング先を解決する。
    ///
    /// - Parameters:
    ///   - windows: 対象アプリのウィンドウ一覧（前面順）。
    ///   - displayBounds: 左右ディスプレイの領域（2台未満の場合は `nil`）。
    ///   - override: アプリ別の手動上書き設定（未指定時は `.auto` 扱い）。
    /// - Returns: 解決された出力ルーティング。
    public static func resolveRouting(
        windows: [WindowInfo],
        displayBounds: DisplayBounds?,
        override: AppRoutingOverride = .auto
    ) -> ResolvedRouting {
        switch override {
        case .left:
            return .leftOnly
        case .right:
            return .rightOnly
        case .both:
            return .stereo
        case .auto:
            guard let side = resolveDisplaySide(windows: windows, displayBounds: displayBounds) else {
                return .stereo
            }
            switch side {
            case .left:
                return .leftOnly
            case .right:
                return .rightOnly
            }
        }
    }

    /// 動作モードとアクティブアプリの前面ウィンドウ位置から、キーボード音量キーの操作対象を決定する。
    ///
    /// - Parameters:
    ///   - mode: 現在の動作モード。
    ///   - activeAppWindows: アクティブアプリのウィンドウ一覧（前面順）。
    ///   - displayBounds: 左右ディスプレイの領域（2台未満の場合は `nil`）。
    /// - Returns: 音量を変更すべき対象（`.master`, `.leftDisplay`, `.rightDisplay`）。
    public static func resolveVolumeTarget(
        mode: OperationMode,
        activeAppWindows: [WindowInfo],
        displayBounds: DisplayBounds?
    ) -> VolumeTarget {
        guard mode == .windowFollow else {
            return .master
        }
        guard let side = resolveDisplaySide(windows: activeAppWindows, displayBounds: displayBounds) else {
            return .master
        }
        switch side {
        case .left:
            return .leftDisplay
        case .right:
            return .rightDisplay
        }
    }

    /// 対象アプリが有効なウィンドウを配置している全ディスプレイ側（左・右）の集合を返す。
    ///
    /// 複数ディスプレイにウィンドウを持つブラウザ等で、再生していない側をクリックした際の出力切替を抑止するために使う。
    public static func resolveDisplaySides(
        windows: [WindowInfo],
        displayBounds: DisplayBounds?,
        override: AppRoutingOverride = .auto
    ) -> Set<DisplaySide> {
        switch override {
        case .left:
            return [.left]
        case .right:
            return [.right]
        case .both:
            return [.left, .right]
        case .auto:
            guard let bounds = displayBounds else {
                return []
            }
            var sides: Set<DisplaySide> = []
            for window in windows {
                guard window.layer == 0,
                      window.isOnScreen,
                      !window.isMinimized,
                      window.bounds.size.width >= 50,
                      window.bounds.size.height >= 50,
                      let side = displaySide(for: window, in: bounds) else {
                    continue
                }
                sides.insert(side)
                if sides.count == 2 {
                    break
                }
            }
            return sides
        }
    }

    /// 前面順のウィンドウ配列から有効な最前面ウィンドウを探し、その中心点が含まれるディスプレイ側を返す。
    private static func resolveDisplaySide(
        windows: [WindowInfo],
        displayBounds: DisplayBounds?
    ) -> DisplaySide? {
        guard let bounds = displayBounds else {
            return nil
        }
        guard let frontWindow = windows.first(where: {
            $0.layer == 0 && $0.isOnScreen && !$0.isMinimized
        }) else {
            return nil
        }
        return displaySide(for: frontWindow, in: bounds)
    }

    /// 1つのウィンドウ中心点が含まれるディスプレイ側を返す。
    private static func displaySide(for window: WindowInfo, in bounds: DisplayBounds) -> DisplaySide? {
        let centerX = window.bounds.origin.x + window.bounds.size.width * 0.5
        let centerY = window.bounds.origin.y + window.bounds.size.height * 0.5
        if rectContains(bounds.left, x: centerX, y: centerY) {
            return .left
        }
        if rectContains(bounds.right, x: centerX, y: centerY) {
            return .right
        }
        return nil
    }

    /// CoreGraphics オーバーレイに依存せず矩形が点 `(x, y)` を含むか判定する。
    private static func rectContains(_ rect: CGRect, x: Double, y: Double) -> Bool {
        guard rect.size.width > 0, rect.size.height > 0 else {
            return false
        }
        let maxX = rect.origin.x + rect.size.width
        let maxY = rect.origin.y + rect.size.height
        return x >= rect.origin.x && x < maxX && y >= rect.origin.y && y < maxY
    }
}
