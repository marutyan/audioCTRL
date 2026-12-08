import Foundation
import Testing
@testable import AudioCTRLCore

@Suite("LockFreeRingBuffer のテスト")
struct LockFreeRingBufferTests {
    @Test("基本的な書き込みと読み出しが一致すること")
    func basicWriteAndRead() {
        let rb = LockFreeRingBuffer(capacityFrames: 8)
        let input: [Float] = [
            0.1, -0.1,
            0.2, -0.2,
            0.3, -0.3,
            0.4, -0.4
        ]
        let written = rb.write(input)
        #expect(written == 4)
        #expect(rb.availableFrames == 4)

        var output = [Float](repeating: 0.0, count: 8)
        let readCount = rb.read(into: &output, frameCount: 4)
        #expect(readCount == 4)
        #expect(rb.availableFrames == 0)
        #expect(output == input)
    }

    @Test("バッファ末尾を跨ぐラップアラウンド読み書きが正しく動作すること")
    func wrapAround() {
        let rb = LockFreeRingBuffer(capacityFrames: 6)

        // 4フレーム書いて4フレーム読む（writeIndex=4, readIndex=4）
        let batch1: [Float] = [1, 2, 3, 4, 5, 6, 7, 8]
        #expect(rb.write(batch1) == 4)
        var out1 = [Float](repeating: 0, count: 8)
        #expect(rb.read(into: &out1, frameCount: 4) == 4)
        #expect(out1 == batch1)

        // さらに5フレーム書く（物理位置 4,5,0,1,2 に跨る）
        let batch2: [Float] = [10, 11, 12, 13, 14, 15, 16, 17, 18, 19]
        #expect(rb.write(batch2) == 5)
        #expect(rb.availableFrames == 5)

        var out2 = [Float](repeating: 0, count: 10)
        #expect(rb.read(into: &out2, frameCount: 5) == 5)
        #expect(out2 == batch2)
        #expect(rb.availableFrames == 0)
    }

    @Test("オーバーラン時に古いフレームが破棄され最新のフレームが残ること")
    func overrunDropsOldestFrames() {
        let rb = LockFreeRingBuffer(capacityFrames: 4)

        // 容量4に3フレーム書き込み
        let first: [Float] = [1, -1, 2, -2, 3, -3]
        #expect(rb.write(first) == 3)

        // さらに3フレーム書き込み（計6フレームなので古い2フレームが破棄され、3, 4, 5, 6が残る）
        let second: [Float] = [4, -4, 5, -5, 6, -6]
        #expect(rb.write(second) == 3)
        #expect(rb.availableFrames == 4)

        var out = [Float](repeating: 0, count: 8)
        #expect(rb.read(into: &out, frameCount: 4) == 4)
        #expect(out == [3, -3, 4, -4, 5, -5, 6, -6])

        // 1回の書き込みで容量を超える6フレームを書いた場合は末尾4フレームのみ残る
        let burst: [Float] = [10, 10, 20, 20, 30, 30, 40, 40, 50, 50, 60, 60]
        #expect(rb.write(burst) == 4)
        #expect(rb.read(into: &out, frameCount: 4) == 4)
        #expect(out == [30, 30, 40, 40, 50, 50, 60, 60])
    }

    @Test("アンダーラン時に直前サンプルから滑らかにフェードアウトすること")
    func underrunSmoothFadeOut() {
        let rb = LockFreeRingBuffer(capacityFrames: 8)
        // 1フレームだけ書き込み
        #expect(rb.write([0.8, -0.4]) == 1)

        // 300フレーム要求 -> 1フレームは実データ、残りは0に向かって減衰
        let totalFrames = 300
        var out = [Float](repeating: 0, count: totalFrames * 2)
        let readCount = rb.read(into: &out, frameCount: totalFrames)
        #expect(readCount == 1)
        #expect(out[0] == 0.8)
        #expect(out[1] == -0.4)

        // フレーム1の絶対値は直前(0.8, 0.4)より小さく、かつ0より大きい（急激に0へ落ちない）
        #expect(out[2] > 0.0 && out[2] < 0.8)
        #expect(out[3] < 0.0 && out[3] > -0.4)

        // 減衰が単調非増加であること
        for f in 1..<totalFrames {
            let prevL = abs(out[(f - 1) * 2])
            let currL = abs(out[f * 2])
            #expect(currL <= prevL)
        }

        // 256フレーム目には十分減衰して 0.0 に収束していること
        #expect(out[(totalFrames - 1) * 2] == 0.0)
        #expect(out[(totalFrames - 1) * 2 + 1] == 0.0)
    }

    @Test("reset でバッファとフェード状態が初期化されること")
    func resetClearsBuffer() {
        let rb = LockFreeRingBuffer(capacityFrames: 8)
        rb.write([0.5, -0.5, 0.6, -0.6])
        #expect(rb.availableFrames == 2)

        rb.reset()
        #expect(rb.availableFrames == 0)

        var out = [Float](repeating: 1.0, count: 4)
        let readCount = rb.read(into: &out, frameCount: 2)
        #expect(readCount == 0)
        #expect(out == [0.0, 0.0, 0.0, 0.0])
    }

    @Test("SPSC の並行読み書きがデータ破損なく完走すること")
    func concurrentSPSC() async {
        let rb = LockFreeRingBuffer(capacityFrames: 64)
        let totalWrites = 2000

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for i in 1...totalWrites {
                    let v = Float(i)
                    rb.write([v, -v, v, -v])
                    if i % 50 == 0 {
                        await Task.yield()
                    }
                }
            }
            group.addTask {
                var buf = [Float](repeating: 0, count: 8)
                for _ in 0..<totalWrites {
                    let n = rb.read(into: &buf, frameCount: 4)
                    for f in 0..<n {
                        let l = buf[f * 2]
                        let r = buf[f * 2 + 1]
                        // 常に L == -R かつ NaN でないこと（フレームが半分だけ上書きされていないこと）
                        #expect(l.isFinite && r.isFinite)
                        #expect(l == -r)
                    }
                    await Task.yield()
                }
            }
        }
    }
}
