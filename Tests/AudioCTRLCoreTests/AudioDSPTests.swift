import Foundation
import Testing
@testable import AudioCTRLCore

@Suite("AudioDSP と DelayLine のテスト")
struct AudioDSPTests {
    @Test("音量→リニアゲイン変換が境界で厳密な 0.0 / 1.0 を返し、中間で -36dB 対数カーブに従うこと")
    func volumeToLinearGain() {
        // 境界条件: 0.0以下は厳密に0.0、1.0以上は厳密に1.0
        #expect(AudioDSP.volumeToLinearGain(0.0) == 0.0)
        #expect(AudioDSP.volumeToLinearGain(-0.5) == 0.0)
        #expect(AudioDSP.volumeToLinearGain(.nan) == 0.0)
        #expect(AudioDSP.volumeToLinearGain(1.0) == 1.0)
        #expect(AudioDSP.volumeToLinearGain(1.5) == 1.0)

        // 中間値: -36dB 対数カーブ (0.25 -> 10^-1.35 ≈ 0.04466836, 0.5 -> 10^-0.9 ≈ 0.12589254, 0.75 -> 10^-0.45 ≈ 0.35481339)
        let gainQuarter = AudioDSP.volumeToLinearGain(0.25)
        let gainHalf = AudioDSP.volumeToLinearGain(0.5)
        let gainThreeQuarters = AudioDSP.volumeToLinearGain(0.75)
        #expect(abs(gainQuarter - 0.04466836) < 1e-5)
        #expect(abs(gainHalf - 0.12589254) < 1e-5)
        #expect(abs(gainThreeQuarters - 0.35481339) < 1e-5)

        // 単調増加性とミュート処理
        #expect(gainQuarter > 0.0 && gainQuarter < gainHalf)
        #expect(gainHalf < gainThreeQuarters && gainThreeQuarters < 1.0)

        #expect(AudioDSP.effectiveGain(volume: 0.8, muted: true) == 0.0)
        #expect(AudioDSP.effectiveGain(volume: 1.0, muted: false) == 1.0)
    }

    @Test(".stereo ルーティングでステレオ幅 1.0 / 0.0 / 0.5 が正しくミキシングされること")
    func stereoWidthCrossfeed() {
        // width = 1.0: 左ディスプレイ(ch0,1)は L、右ディスプレイ(ch2,3)は R
        let fullWidth = AudioDSP.routeAndMix(
            left: 0.8,
            right: -0.4,
            routing: .stereo,
            stereoWidth: 1.0,
            balance: 0.0
        )
        #expect(abs(fullWidth.ch0 - 0.8) < 1e-6)
        #expect(abs(fullWidth.ch1 - 0.8) < 1e-6)
        #expect(abs(fullWidth.ch2 - (-0.4)) < 1e-6)
        #expect(abs(fullWidth.ch3 - (-0.4)) < 1e-6)

        // width = 0.0: デュアルモノ (L + R) * 0.5 = (0.8 - 0.4) * 0.5 = 0.2
        let dualMono = AudioDSP.routeAndMix(
            left: 0.8,
            right: -0.4,
            routing: .stereo,
            stereoWidth: 0.0,
            balance: 0.0
        )
        #expect(abs(dualMono.ch0 - 0.2) < 1e-6)
        #expect(abs(dualMono.ch1 - 0.2) < 1e-6)
        #expect(abs(dualMono.ch2 - 0.2) < 1e-6)
        #expect(abs(dualMono.ch3 - 0.2) < 1e-6)

        // width = 0.5: クロスフィード c = (1 - 0.5) * 0.5 = 0.25
        // left = 0.8 * 0.75 + (-0.4) * 0.25 = 0.6 - 0.1 = 0.5
        // right = (-0.4) * 0.75 + 0.8 * 0.25 = -0.3 + 0.2 = -0.1
        let halfWidth = AudioDSP.routeAndMix(
            left: 0.8,
            right: -0.4,
            routing: .stereo,
            stereoWidth: 0.5,
            balance: 0.0
        )
        #expect(abs(halfWidth.ch0 - 0.5) < 1e-6)
        #expect(abs(halfWidth.ch1 - 0.5) < 1e-6)
        #expect(abs(halfWidth.ch2 - (-0.1)) < 1e-6)
        #expect(abs(halfWidth.ch3 - (-0.1)) < 1e-6)
    }

    @Test(".leftOnly と .rightOnly ルーティングで対象側へステレオ出力し反対側が無音になること")
    func singleDisplayRouting() {
        let leftOnly = AudioDSP.routeAndMix(
            left: 0.6,
            right: -0.3,
            routing: .leftOnly,
            stereoWidth: 0.5,
            balance: 0.0
        )
        #expect(abs(leftOnly.ch0 - 0.6) < 1e-6)
        #expect(abs(leftOnly.ch1 - (-0.3)) < 1e-6)
        #expect(leftOnly.ch2 == 0.0)
        #expect(leftOnly.ch3 == 0.0)

        let rightOnly = AudioDSP.routeAndMix(
            left: 0.6,
            right: -0.3,
            routing: .rightOnly,
            stereoWidth: 0.5,
            balance: 0.0
        )
        #expect(rightOnly.ch0 == 0.0)
        #expect(rightOnly.ch1 == 0.0)
        #expect(abs(rightOnly.ch2 - 0.6) < 1e-6)
        #expect(abs(rightOnly.ch3 - (-0.3)) < 1e-6)
    }

    @Test("左右バランス調整が期待通りに片側を減衰させること")
    func balanceControl() {
        // balance = -1.0 (完全に左) -> R側が 0.0
        let fullLeft = AudioDSP.routeAndMix(
            left: 0.5,
            right: 0.5,
            routing: .stereo,
            stereoWidth: 1.0,
            balance: -1.0
        )
        #expect(abs(fullLeft.ch0 - 0.5) < 1e-6)
        #expect(fullLeft.ch2 == 0.0)

        // balance = +0.5 (右寄り) -> L側が 0.5倍 = 0.25、R側が 1.0倍 = 0.5
        let rightBias = AudioDSP.routeAndMix(
            left: 0.5,
            right: 0.5,
            routing: .stereo,
            stereoWidth: 1.0,
            balance: 0.5
        )
        #expect(abs(rightBias.ch0 - 0.25) < 1e-6)
        #expect(abs(rightBias.ch2 - 0.5) < 1e-6)
    }

    @Test("ソフトリミッターが [-1.0, 1.0] に収め、NaN / Inf を 0.0 へ保護すること")
    func softLimiterSafety() {
        #expect(AudioDSP.softLimit(.nan) == 0.0)
        #expect(AudioDSP.softLimit(.infinity) == 0.0)
        #expect(AudioDSP.softLimit(-.infinity) == 0.0)

        let overPositive = AudioDSP.softLimit(10.0)
        let overNegative = AudioDSP.softLimit(-10.0)
        #expect(overPositive > 0.99 && overPositive <= 1.0)
        #expect(overNegative < -0.99 && overNegative >= -1.0)

        // ゼロはゼロのまま
        #expect(AudioDSP.softLimit(0.0) == 0.0)

        // 4ch版の確認
        let quad = AudioDSP.softLimit(QuadSample(ch0: .nan, ch1: 5.0, ch2: -5.0, ch3: .infinity))
        #expect(quad.ch0 == 0.0)
        #expect(quad.ch1 > 0.99 && quad.ch1 <= 1.0)
        #expect(quad.ch2 < -0.99 && quad.ch2 >= -1.0)
        #expect(quad.ch3 == 0.0)
    }

    @Test("DelayLine が指定ミリ秒分のサンプル遅延と 50ms 上限クランプを行うこと")
    func delayLineTiming() {
        // 48kHz, 10ms -> 480 サンプル遅延
        var delay = DelayLine(sampleRate: 48_000.0, delayMs: 10.0)
        #expect(delay.delaySamples == 480)

        // インパルスを時刻 0 に入力
        #expect(delay.process(1.0) == 0.0)
        for _ in 1..<480 {
            #expect(delay.process(0.0) == 0.0)
        }
        // 480サンプル後にインパルスが出力される
        #expect(delay.process(0.0) == 1.0)
        #expect(delay.process(0.0) == 0.0)

        // 0ms なら即時出力
        delay.setDelay(ms: 0.0)
        #expect(delay.delaySamples == 0)
        #expect(delay.process(0.75) == 0.75)

        // 100ms を渡しても 50ms (2400 サンプル) にクランプされる
        delay.setDelay(ms: 100.0)
        #expect(delay.delayMs == 50.0)
        #expect(delay.delaySamples == 2400)

        // reset で状態クリア
        delay.reset()
        #expect(delay.process(0.0) == 0.0)
    }
}
