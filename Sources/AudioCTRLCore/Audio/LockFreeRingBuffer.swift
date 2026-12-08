import Foundation
import Synchronization

/// リアルタイムオーディオスレッド間で安全にステレオ `Float` フレームを受け渡す SPSC ロックフリーリングバッファ。
public final class LockFreeRingBuffer: @unchecked Sendable {
    /// 1フレームあたりのチャンネル数（ステレオ L/R）。
    public static let channelsPerFrame = 2

    /// アンダーラン時のフェードアウト減衰係数（1フレームごとの乗数）。
    private static let underrunFadeDecay: Float = 0.95
    /// フェードアウト時に無音とみなす閾値。
    private static let silenceThreshold: Float = 1e-6

    /// リングバッファの最大保持フレーム数。
    public let capacityFrames: Int

    /// インターリーブされたステレオ PCM データを保持する連続メモリ領域。
    private let buffer: UnsafeMutablePointer<Float>
    /// 次に読み出す論理フレームインデックス（単調増加）。
    private let readIndex = Atomic<Int>(0)
    /// 次に書き込む論理フレームインデックス（単調増加）。
    private let writeIndex = Atomic<Int>(0)

    /// 最後に出力した左チャンネルサンプル（リーダースレッド専用）。
    private var lastLeft: Float = 0.0
    /// 最後に出力した右チャンネルサンプル（リーダースレッド専用）。
    private var lastRight: Float = 0.0

    /// 指定されたフレーム容量でリングバッファを初期化する。
    public init(capacityFrames: Int) {
        precondition(capacityFrames > 0, "capacityFrames must be greater than 0")
        self.capacityFrames = capacityFrames
        let totalSamples = capacityFrames * Self.channelsPerFrame
        self.buffer = UnsafeMutablePointer<Float>.allocate(capacity: totalSamples)
        self.buffer.initialize(repeating: 0.0, count: totalSamples)
    }

    deinit {
        buffer.deinitialize(count: capacityFrames * Self.channelsPerFrame)
        buffer.deallocate()
    }

    /// 現在バッファ内に蓄積されている利用可能なフレーム数。
    public var availableFrames: Int {
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .acquiring)
        return max(0, min(capacityFrames, w - r))
    }

    /// ステレオインターリーブ配列をバッファへ書き込む。オーバーラン時は古いフレームを破棄する。
    /// - Parameters:
    ///   - source: インターリーブされたステレオ `Float` データのポインタ（`frameCount * 2` 要素以上）。
    ///   - frameCount: 書き込むフレーム数。
    /// - Returns: 実際にバッファへ保持されたフレーム数。
    @discardableResult
    public func write(from source: UnsafePointer<Float>, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }

        // 容量を超える入力が来た場合は末尾の capacityFrames 分のみを保持する。
        let framesToWrite: Int
        let sourceOffsetFrames: Int
        if frameCount > capacityFrames {
            framesToWrite = capacityFrames
            sourceOffsetFrames = frameCount - capacityFrames
        } else {
            framesToWrite = frameCount
            sourceOffsetFrames = 0
        }

        let currentWrite = writeIndex.load(ordering: .relaxed)

        // オーバーラン時は古いフレームを破棄するため readIndex を前進させる。
        while true {
            let currentRead = readIndex.load(ordering: .acquiring)
            let used = currentWrite - currentRead
            let free = capacityFrames - used
            if free >= framesToWrite {
                break
            }
            let dropCount = framesToWrite - free
            let desiredRead = currentRead + dropCount
            let (exchanged, _) = readIndex.compareExchange(
                expected: currentRead,
                desired: desiredRead,
                ordering: .acquiringAndReleasing
            )
            if exchanged {
                break
            }
        }

        // ラップアラウンドを考慮して 1 回または 2 回のコピーで書き込む。
        let srcPtr = source.advanced(by: sourceOffsetFrames * Self.channelsPerFrame)
        let startPhysicalFrame = currentWrite % capacityFrames
        let firstPartFrames = min(framesToWrite, capacityFrames - startPhysicalFrame)
        let secondPartFrames = framesToWrite - firstPartFrames

        let dstFirst = buffer.advanced(by: startPhysicalFrame * Self.channelsPerFrame)
        dstFirst.update(from: srcPtr, count: firstPartFrames * Self.channelsPerFrame)

        if secondPartFrames > 0 {
            let srcSecond = srcPtr.advanced(by: firstPartFrames * Self.channelsPerFrame)
            buffer.update(from: srcSecond, count: secondPartFrames * Self.channelsPerFrame)
        }

        writeIndex.store(currentWrite + framesToWrite, ordering: .releasing)
        return framesToWrite
    }

    /// インターリーブ配列（`[L0, R0, L1, R1, ...]`）からフレームを書き込む便利メソッド。
    @discardableResult
    public func write(_ samples: [Float]) -> Int {
        let frameCount = samples.count / Self.channelsPerFrame
        guard frameCount > 0 else { return 0 }
        return samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return 0 }
            return write(from: base, frameCount: frameCount)
        }
    }

    /// バッファから指定フレーム数を読み出す。不足分は直前サンプルから滑らかにフェードアウトして埋める。
    /// - Parameters:
    ///   - destination: 読み出し先ポインタ（`frameCount * 2` 要素以上）。
    ///   - frameCount: 要求フレーム数。
    /// - Returns: バッファから実際に読み出せた有効フレーム数（フェードアウト分は含まない）。
    @discardableResult
    public func read(into destination: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }

        var framesRead = 0

        // オーバーランで writer が readIndex を進めた場合は再試行し、破損データを防ぐ。
        while true {
            let currentRead = readIndex.load(ordering: .acquiring)
            let currentWrite = writeIndex.load(ordering: .acquiring)
            let available = max(0, currentWrite - currentRead)
            let toRead = min(frameCount, available)

            if toRead == 0 {
                framesRead = 0
                break
            }

            let startPhysicalFrame = currentRead % capacityFrames
            let firstPartFrames = min(toRead, capacityFrames - startPhysicalFrame)
            let secondPartFrames = toRead - firstPartFrames

            let srcFirst = buffer.advanced(by: startPhysicalFrame * Self.channelsPerFrame)
            destination.update(from: srcFirst, count: firstPartFrames * Self.channelsPerFrame)

            if secondPartFrames > 0 {
                let dstSecond = destination.advanced(by: firstPartFrames * Self.channelsPerFrame)
                dstSecond.update(from: buffer, count: secondPartFrames * Self.channelsPerFrame)
            }

            let (exchanged, _) = readIndex.compareExchange(
                expected: currentRead,
                desired: currentRead + toRead,
                ordering: .acquiringAndReleasing
            )
            if exchanged {
                framesRead = toRead
                break
            }
        }

        if framesRead > 0 {
            let lastIdx = (framesRead - 1) * Self.channelsPerFrame
            lastLeft = destination[lastIdx]
            lastRight = destination[lastIdx + 1]
        }

        // アンダーラン時は直前のサンプルから指数減衰させてプチノイズを防ぐ。
        if framesRead < frameCount {
            var l = lastLeft
            var r = lastRight
            for frame in framesRead..<frameCount {
                l *= Self.underrunFadeDecay
                r *= Self.underrunFadeDecay
                if abs(l) < Self.silenceThreshold { l = 0.0 }
                if abs(r) < Self.silenceThreshold { r = 0.0 }
                let idx = frame * Self.channelsPerFrame
                destination[idx] = l
                destination[idx + 1] = r
            }
            lastLeft = l
            lastRight = r
        }

        return framesRead
    }

    /// 指定フレーム数を読み出してインターリーブ配列へ格納する便利メソッド。
    @discardableResult
    public func read(into samples: inout [Float], frameCount: Int) -> Int {
        let requiredCount = frameCount * Self.channelsPerFrame
        if samples.count < requiredCount {
            samples = [Float](repeating: 0.0, count: requiredCount)
        }
        return samples.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return 0 }
            return read(into: base, frameCount: frameCount)
        }
    }

    /// バッファの内容と内部状態を初期化する。
    public func reset() {
        let currentWrite = writeIndex.load(ordering: .acquiring)
        readIndex.store(currentWrite, ordering: .releasing)
        lastLeft = 0.0
        lastRight = 0.0
    }
}
