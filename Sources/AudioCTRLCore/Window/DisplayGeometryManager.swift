import Foundation

/// 複数ディスプレイの画面領域から左右のディスプレイ境界を特定するマネージャ。
public enum DisplayGeometryManager {
    /// ディスプレイ領域配列から左右ディスプレイの `DisplayBounds` を解決する。
    ///
    /// - Parameters:
    ///   - displayRects: 接続されている各ディスプレイの画面座標矩形配列。
    ///   - swapDisplays: `true` の場合、特定した左右ディスプレイの割り当てを入れ替える。
    /// - Returns: 左右ディスプレイ領域。ディスプレイが 2 台未満の場合は `nil`。
    public static func resolveDisplayBounds(
        from displayRects: [CGRect],
        swapDisplays: Bool = false
    ) -> DisplayBounds? {
        guard displayRects.count >= 2 else {
            return nil
        }

        // X座標（origin.x、同値なら中心 X）が最小のものを左、最大のものを右として特定する。
        let sorted = displayRects.sorted { (lhs: CGRect, rhs: CGRect) -> Bool in
            let lhsMinX = min(lhs.origin.x, lhs.origin.x + lhs.size.width)
            let rhsMinX = min(rhs.origin.x, rhs.origin.x + rhs.size.width)
            if lhsMinX != rhsMinX {
                return lhsMinX < rhsMinX
            }
            let lhsMidX = lhs.origin.x + lhs.size.width * 0.5
            let rhsMidX = rhs.origin.x + rhs.size.width * 0.5
            return lhsMidX < rhsMidX
        }

        guard let leftMost = sorted.first, let rightMost = sorted.last else {
            return nil
        }

        if swapDisplays {
            return DisplayBounds(left: rightMost, right: leftMost)
        } else {
            return DisplayBounds(left: leftMost, right: rightMost)
        }
    }
}
