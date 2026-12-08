import Foundation

/// 4チャンネル出力（左ディスプレイ ch0-1、右ディスプレイ ch2-3）を表すステレオペアフレーム。
public struct QuadSample: Sendable, Equatable {
    /// 左ディスプレイの左チャンネル (ch0)。
    public var ch0: Float
    /// 左ディスプレイの右チャンネル (ch1)。
    public var ch1: Float
    /// 右ディスプレイの左チャンネル (ch2)。
    public var ch2: Float
    /// 右ディスプレイの右チャンネル (ch3)。
    public var ch3: Float

    /// 無音の 4チャンネルフレーム。
    public static let zero = QuadSample(ch0: 0, ch1: 0, ch2: 0, ch3: 0)

    /// 4チャンネルフレームを初期化する。
    public init(ch0: Float, ch1: Float, ch2: Float, ch3: Float) {
        self.ch0 = ch0
        self.ch1 = ch1
        self.ch2 = ch2
        self.ch3 = ch3
    }
}

/// 純粋関数ベースのオーディオ DSP ミキサー群。
public enum AudioDSP {
    /// 音量変換に用いる最小デシベル値（-36 dB）。低音量域の下限を確保しつつ 50% で約 -18 dB とする。
    public static let minGainDecibels: Double = -36.0

    /// 正規化音量（`0.0...1.0`）を対数カーブ（-36dB〜0dB、例: `0.5 -> 約 0.1259 (-18 dB)`）でリニアゲインへ変換する。
    /// `0.0` 以下は厳密に `0.0`、`1.0` 以上は厳密に `1.0` を返す。
    public static func volumeToLinearGain(_ volume: Double) -> Float {
        if volume <= 0.0 || !volume.isFinite {
            return 0.0
        }
        if volume >= 1.0 {
            return 1.0
        }
        let db = minGainDecibels * (1.0 - volume)
        return Float(pow(10.0, db / 20.0))
    }

    /// ミュート状態を考慮した実効リニアゲインを返す。
    public static func effectiveGain(volume: Double, muted: Bool) -> Float {
        muted ? 0.0 : volumeToLinearGain(volume)
    }

    /// 入力ステレオフレームに左右バランス・ステレオ幅（クロスフィード）・ルーティングを適用し、4チャンネル出力を生成する。
    ///
    /// - Parameters:
    ///   - left: 入力左チャンネルサンプル。
    ///   - right: 入力右チャンネルサンプル。
    ///   - routing: 解決済みの出力ルーティング。
    ///   - stereoWidth: `.stereo` 時のステレオ幅（`0.0` でデュアルモノ、`1.0` で完全分離、`0<w<1` で `(1-w)*0.5` クロスフィード）。
    ///   - balance: 左右バランス（`-1.0` で左のみ、`0.0` で中央、`+1.0` で右のみ）。
    /// - Returns: 4チャンネル出力 `QuadSample`。
    public static func routeAndMix(
        left: Float,
        right: Float,
        routing: ResolvedRouting,
        stereoWidth: Double,
        balance: Double
    ) -> QuadSample {
        // バランス処理: 中央(0.0)から左右へ振った分だけ反対側を線形減衰させる。
        let clampedBalance = balance.isFinite ? min(max(balance, -1.0), 1.0) : 0.0
        let leftBalanceGain: Float = clampedBalance > 0.0 ? Float(1.0 - clampedBalance) : 1.0
        let rightBalanceGain: Float = clampedBalance < 0.0 ? Float(1.0 + clampedBalance) : 1.0

        let balL = left * leftBalanceGain
        let balR = right * rightBalanceGain

        switch routing {
        case .stereo:
            // クロスフィード係数 c = (1 - w) * 0.5 により、主成分 (1 - c) + 反対成分 c で総和 1.0 を保つ。
            let clampedWidth = stereoWidth.isFinite ? min(max(stereoWidth, 0.0), 1.0) : 1.0
            let crossfeed = Float((1.0 - clampedWidth) * 0.5)
            let direct = 1.0 - crossfeed
            let leftDisplaySignal = balL * direct + balR * crossfeed
            let rightDisplaySignal = balR * direct + balL * crossfeed
            return QuadSample(
                ch0: leftDisplaySignal,
                ch1: leftDisplaySignal,
                ch2: rightDisplaySignal,
                ch3: rightDisplaySignal
            )

        case .leftOnly:
            return QuadSample(ch0: balL, ch1: balR, ch2: 0.0, ch3: 0.0)

        case .rightOnly:
            return QuadSample(ch0: 0.0, ch1: 0.0, ch2: balL, ch3: balR)
        }
    }

    /// `tanh` によるソフトリミッター。`NaN` や `Inf` は `0.0` へ保護し、出力を `[-1.0, 1.0]` に収める。
    public static func softLimit(_ sample: Float) -> Float {
        guard sample.isFinite else { return 0.0 }
        let limited = Float(tanh(Double(sample)))
        return min(max(limited, -1.0), 1.0)
    }

    /// `QuadSample` の全4チャンネルへソフトリミッターを適用する。
    public static func softLimit(_ frame: QuadSample) -> QuadSample {
        QuadSample(
            ch0: softLimit(frame.ch0),
            ch1: softLimit(frame.ch1),
            ch2: softLimit(frame.ch2),
            ch3: softLimit(frame.ch3)
        )
    }

    /// 音量・ミュート・バランス・ルーティング・ソフトリミッターを一括適用する統合ミキシング関数。
    public static func processFrame(
        left: Float,
        right: Float,
        routing: ResolvedRouting,
        stereoWidth: Double,
        balance: Double,
        masterGain: Float,
        leftDisplayGain: Float,
        rightDisplayGain: Float
    ) -> QuadSample {
        let routed = routeAndMix(
            left: left,
            right: right,
            routing: routing,
            stereoWidth: stereoWidth,
            balance: balance
        )
        let leftScale = masterGain * leftDisplayGain
        let rightScale = masterGain * rightDisplayGain
        let scaled = QuadSample(
            ch0: routed.ch0 * leftScale,
            ch1: routed.ch1 * leftScale,
            ch2: routed.ch2 * rightScale,
            ch3: routed.ch3 * rightScale
        )
        return softLimit(scaled)
    }
}

/// 最大 50ms までの遅延補正を行うステートフルなディレイライン。
public struct DelayLine: Sendable {
    /// 設定可能な最大遅延時間 [ms]。
    public static let maxDelayMs: Double = 50.0

    /// 動作サンプルレート [Hz]。
    public let sampleRate: Double
    /// 現在の遅延時間 [ms]。
    public private(set) var delayMs: Double
    /// 現在の遅延サンプル数。
    public private(set) var delaySamples: Int

    private var buffer: [Float]
    private var writeIndex: Int = 0

    /// サンプルレートと初期遅延時間 [ms] を指定してディレイラインを初期化する。
    public init(sampleRate: Double, delayMs: Double = 0.0) {
        precondition(sampleRate > 0.0 && sampleRate.isFinite, "sampleRate must be positive and finite")
        self.sampleRate = sampleRate
        let maxSamples = Int(ceil((Self.maxDelayMs / 1000.0) * sampleRate))
        self.buffer = [Float](repeating: 0.0, count: max(1, maxSamples + 1))
        self.delayMs = 0.0
        self.delaySamples = 0
        setDelay(ms: delayMs)
    }

    /// 遅延時間 [ms]（`0.0...50.0` にクランプ）を更新する。
    public mutating func setDelay(ms: Double) {
        let clamped = ms.isFinite ? min(max(ms, 0.0), Self.maxDelayMs) : 0.0
        self.delayMs = clamped
        self.delaySamples = Int(((clamped / 1000.0) * sampleRate).rounded())
    }

    /// 1サンプルを入力し、設定された遅延後のサンプルを返す。
    public mutating func process(_ sample: Float) -> Float {
        let capacity = buffer.count
        buffer[writeIndex] = sample.isFinite ? sample : 0.0
        let readIndex = (writeIndex - delaySamples + capacity) % capacity
        let output = buffer[readIndex]
        writeIndex = (writeIndex + 1) % capacity
        return output
    }

    /// 内部バッファを無音にリセットする。
    public mutating func reset() {
        for index in buffer.indices {
            buffer[index] = 0.0
        }
        writeIndex = 0
    }
}
