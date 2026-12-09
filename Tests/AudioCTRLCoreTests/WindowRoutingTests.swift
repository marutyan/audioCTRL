import Foundation
import Testing
@testable import AudioCTRLCore

@Suite("DisplayGeometryManager と WindowRoutingEngine のテスト")
struct WindowRoutingTests {
    private static func rect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> CGRect {
        CGRect(origin: CGPoint(x: x, y: y), size: CGSize(width: width, height: height))
    }

    private let leftRect = Self.rect(-1920, 0, 1920, 1080)
    private let centerRect = Self.rect(0, 0, 1920, 1080)
    private let rightRect = Self.rect(1920, 0, 1920, 1080)

    @Test("DisplayGeometryManager が2台未満で nil を返し、2台以上で左右を特定・入替できること")
    func resolveDisplayBounds() {
        #expect(DisplayGeometryManager.resolveDisplayBounds(from: []) == nil)
        #expect(DisplayGeometryManager.resolveDisplayBounds(from: [leftRect]) == nil)

        // 2台（順番が逆でも X 座標最小が左、最大が右）
        let twoDisplays = DisplayGeometryManager.resolveDisplayBounds(from: [rightRect, leftRect])
        #expect(twoDisplays == DisplayBounds(left: leftRect, right: rightRect))

        // swapDisplays = true で左右入替
        let swapped = DisplayGeometryManager.resolveDisplayBounds(
            from: [rightRect, leftRect],
            swapDisplays: true
        )
        #expect(swapped == DisplayBounds(left: rightRect, right: leftRect))

        // 3台の場合は最小 X と最大 X が選ばれる
        let threeDisplays = DisplayGeometryManager.resolveDisplayBounds(
            from: [centerRect, rightRect, leftRect]
        )
        #expect(threeDisplays == DisplayBounds(left: leftRect, right: rightRect))
    }

    @Test("手動上書き (.left / .right / .both) がウィンドウ位置より最優先されること")
    func manualOverridesTakePrecedence() {
        let bounds = DisplayBounds(left: leftRect, right: rightRect)
        // ウィンドウは左画面にある
        let windowInLeft = WindowInfo(
            ownerPID: 100,
            bounds: Self.rect(-1000, 100, 800, 600),
            isOnScreen: true,
            layer: 0,
            isMinimized: false
        )

        #expect(
            WindowRoutingEngine.resolveRouting(
                windows: [windowInLeft],
                displayBounds: bounds,
                override: .right
            ) == .rightOnly
        )
        #expect(
            WindowRoutingEngine.resolveRouting(
                windows: [windowInLeft],
                displayBounds: bounds,
                override: .both
            ) == .stereo
        )
        #expect(
            WindowRoutingEngine.resolveRouting(
                windows: [],
                displayBounds: nil,
                override: .left
            ) == .leftOnly
        )
    }

    @Test(".auto 時は layer == 0 && isOnScreen && !isMinimized な最初のウィンドウ中心点で判定すること")
    func autoRoutingFiltersInvalidWindows() {
        let bounds = DisplayBounds(left: leftRect, right: rightRect)

        // 前面3つは除外対象（メニューバー等 layer!=0、非表示、最小化）
        let nonZeroLayer = WindowInfo(
            ownerPID: 100,
            bounds: Self.rect(-1500, 0, 200, 200),
            isOnScreen: true,
            layer: 25,
            isMinimized: false
        )
        let offScreen = WindowInfo(
            ownerPID: 100,
            bounds: Self.rect(-1500, 0, 200, 200),
            isOnScreen: false,
            layer: 0,
            isMinimized: false
        )
        let minimized = WindowInfo(
            ownerPID: 100,
            bounds: Self.rect(-1500, 0, 200, 200),
            isOnScreen: true,
            layer: 0,
            isMinimized: true
        )
        // 4つ目が有効で右ディスプレイにある
        let validRightWindow = WindowInfo(
            ownerPID: 100,
            bounds: Self.rect(2000, 100, 800, 600),
            isOnScreen: true,
            layer: 0,
            isMinimized: false
        )

        let resolved = WindowRoutingEngine.resolveRouting(
            windows: [nonZeroLayer, offScreen, minimized, validRightWindow],
            displayBounds: bounds,
            override: .auto
        )
        #expect(resolved == .rightOnly)
    }

    @Test("判定不能時（ディスプレイ1台、ウィンドウなし、画面外）は .stereo にフォールバックすること")
    func autoRoutingFallbacksToStereo() {
        let bounds = DisplayBounds(left: leftRect, right: rightRect)
        let outsideWindow = WindowInfo(
            ownerPID: 100,
            bounds: Self.rect(500, 100, 400, 400),
            isOnScreen: true,
            layer: 0,
            isMinimized: false
        )

        // 画面外（2台の中間・未登録領域）
        #expect(
            WindowRoutingEngine.resolveRouting(
                windows: [outsideWindow],
                displayBounds: bounds,
                override: .auto
            ) == .stereo
        )
        // ウィンドウなし
        #expect(
            WindowRoutingEngine.resolveRouting(
                windows: [],
                displayBounds: bounds,
                override: .auto
            ) == .stereo
        )
        // displayBounds == nil
        #expect(
            WindowRoutingEngine.resolveRouting(
                windows: [outsideWindow],
                displayBounds: nil,
                override: .auto
            ) == .stereo
        )
    }

    @Test("キーボード音量キーの対象がモードとウィンドウ位置に応じて決定されること")
    func volumeTargetResolution() {
        let bounds = DisplayBounds(left: leftRect, right: rightRect)
        let windowInLeft = WindowInfo(
            ownerPID: 200,
            bounds: Self.rect(-1600, 100, 1000, 700),
            isOnScreen: true,
            layer: 0,
            isMinimized: false
        )
        let windowInRight = WindowInfo(
            ownerPID: 200,
            bounds: Self.rect(2100, 100, 1000, 700),
            isOnScreen: true,
            layer: 0,
            isMinimized: false
        )

        // .stereo モードではウィンドウ位置に関わらず常に .master
        #expect(
            WindowRoutingEngine.resolveVolumeTarget(
                mode: .stereo,
                activeAppWindows: [windowInLeft],
                displayBounds: bounds
            ) == .master
        )

        // .windowFollow モードでは左右ディスプレイに対応
        #expect(
            WindowRoutingEngine.resolveVolumeTarget(
                mode: .windowFollow,
                activeAppWindows: [windowInLeft],
                displayBounds: bounds
            ) == .leftDisplay
        )
        #expect(
            WindowRoutingEngine.resolveVolumeTarget(
                mode: .windowFollow,
                activeAppWindows: [windowInRight],
                displayBounds: bounds
            ) == .rightDisplay
        )

        // .windowFollow で判定不能時は .master にフォールバック
        #expect(
            WindowRoutingEngine.resolveVolumeTarget(
                mode: .windowFollow,
                activeAppWindows: [],
                displayBounds: bounds
            ) == .master
        )
        #expect(
            WindowRoutingEngine.resolveVolumeTarget(
                mode: .windowFollow,
                activeAppWindows: [windowInLeft],
                displayBounds: nil
            ) == .master
        )
    }

    @Test("resolveDisplaySides がマルチウィンドウ時に左右両側を返し、無効ウィンドウを除外すること")
    func multiWindowDisplaySides() {
        let bounds = DisplayBounds(left: leftRect, right: rightRect)
        let leftWin = WindowInfo(
            ownerPID: 300,
            bounds: Self.rect(-1500, 100, 1000, 700),
            isOnScreen: true,
            layer: 0,
            isMinimized: false
        )
        let rightWin = WindowInfo(
            ownerPID: 300,
            bounds: Self.rect(2100, 100, 1000, 700),
            isOnScreen: true,
            layer: 0,
            isMinimized: false
        )
        let tinyRightWin = WindowInfo(
            ownerPID: 300,
            bounds: Self.rect(2100, 100, 20, 20),
            isOnScreen: true,
            layer: 0,
            isMinimized: false
        )
        let minimizedRightWin = WindowInfo(
            ownerPID: 300,
            bounds: Self.rect(2100, 100, 800, 600),
            isOnScreen: true,
            layer: 0,
            isMinimized: true
        )
        let overlayRightWin = WindowInfo(
            ownerPID: 300,
            bounds: Self.rect(2100, 100, 800, 600),
            isOnScreen: true,
            layer: 25,
            isMinimized: false
        )

        // 左右両方にウィンドウがあれば前面順に関わらず [.left, .right]
        #expect(
            WindowRoutingEngine.resolveDisplaySides(
                windows: [leftWin, rightWin],
                displayBounds: bounds
            ) == [.left, .right]
        )
        #expect(
            WindowRoutingEngine.resolveDisplaySides(
                windows: [rightWin, leftWin],
                displayBounds: bounds
            ) == [.left, .right]
        )

        // 片側だけ＋右側の極小・最小化・layer!=0は無視されること
        #expect(
            WindowRoutingEngine.resolveDisplaySides(
                windows: [leftWin, tinyRightWin, minimizedRightWin, overlayRightWin],
                displayBounds: bounds
            ) == [.left]
        )
        #expect(
            WindowRoutingEngine.resolveDisplaySides(
                windows: [rightWin],
                displayBounds: bounds
            ) == [.right]
        )

        // 手動上書きがウィンドウ配置より優先されること
        #expect(
            WindowRoutingEngine.resolveDisplaySides(
                windows: [leftWin, rightWin],
                displayBounds: bounds,
                override: .left
            ) == [.left]
        )
        #expect(
            WindowRoutingEngine.resolveDisplaySides(
                windows: [leftWin, rightWin],
                displayBounds: bounds,
                override: .right
            ) == [.right]
        )
        #expect(
            WindowRoutingEngine.resolveDisplaySides(
                windows: [leftWin],
                displayBounds: bounds,
                override: .both
            ) == [.left, .right]
        )
    }
}
