import Foundation
import Testing
@testable import AudioCTRLCore

@Suite("Models と AppSettingsStore のテスト")
struct ModelsAndStoreTests {
    @Test("AudioSettings の既定値が仕様通りであること")
    func defaultSettings() {
        let settings = AudioSettings()
        #expect(settings.mode == .stereo)
        #expect(settings.leftDeviceUID == nil)
        #expect(settings.rightDeviceUID == nil)
        #expect(settings.swapDisplays == false)
        #expect(settings.stereoWidth == 1.0)
        #expect(settings.balance == 0.0)
        #expect(settings.leftDelayMs == 0.0)
        #expect(settings.rightDelayMs == 0.0)
        #expect(settings.masterVolume == 0.7)
        #expect(settings.leftVolume == 0.7)
        #expect(settings.rightVolume == 0.7)
        #expect(settings.masterMuted == false)
        #expect(settings.leftMuted == false)
        #expect(settings.rightMuted == false)
        #expect(settings.appOverrides.isEmpty)
        #expect(settings.appVolumes.isEmpty)
        #expect(settings.appMuted.isEmpty)
        #expect(settings.launchAtLogin == false)
    }

    @Test("欠損キーを含む JSON からデコードしても既定値へフォールバックすること")
    func partialJsonDecode() throws {
        let json = """
        {
          "mode": "windowFollow",
          "masterVolume": 0.5,
          "appOverrides": {
            "com.apple.Safari": "left"
          }
        }
        """
        let data = try #require(json.data(using: .utf8))
        let decoded = try JSONDecoder().decode(AudioSettings.self, from: data)

        #expect(decoded.mode == .windowFollow)
        #expect(decoded.masterVolume == 0.5)
        #expect(decoded.appOverrides == ["com.apple.Safari": .left])
        // 未指定項目は既定値
        #expect(decoded.stereoWidth == 1.0)
        #expect(decoded.leftVolume == 0.7)
        #expect(decoded.launchAtLogin == false)
    }

    @Test("AppSettingsStore でファイル不在時は既定値を返し、保存と再読み込みが一致すること")
    func storeSaveAndLoad() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioCTRLTests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = tempDir.appendingPathComponent("nested/settings.json", isDirectory: false)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let store = AppSettingsStore(fileURL: fileURL)

        // ファイルが存在しない場合は既定値
        let initial = try await store.load()
        #expect(initial == AudioSettings())

        // カスタム設定を保存して再読み込み
        var modified = AudioSettings()
        modified.mode = .windowFollow
        modified.leftDeviceUID = "uid-left"
        modified.rightDeviceUID = "uid-right"
        modified.swapDisplays = true
        modified.stereoWidth = 0.6
        modified.balance = -0.25
        modified.leftDelayMs = 12.5
        modified.rightDelayMs = 0.0
        modified.masterVolume = 0.85
        modified.masterMuted = true
        modified.appOverrides = ["com.spotify.client": .both]
        modified.appVolumes = ["com.spotify.client": 0.4]
        modified.appMuted = ["com.spotify.client": false]
        modified.launchAtLogin = true

        try await store.save(modified)
        let reloaded = try await store.load()
        #expect(reloaded == modified)

        // リセット後は既定値に戻る
        let resetSettings = try await store.reset()
        #expect(resetSettings == AudioSettings())
        let afterReset = try await store.load()
        #expect(afterReset == AudioSettings())
    }

    @Test("同期音量更新で全音量が揃い、個別更新では指定側のみ変わること")
    func synchronizedAndIndividualVolume() {
        var settings = AudioSettings()

        // 同期更新: master / left / right が揃う
        settings.setSynchronizedVolume(0.45)
        #expect(settings.masterVolume == 0.45)
        #expect(settings.leftVolume == 0.45)
        #expect(settings.rightVolume == 0.45)

        // 個別更新: 右のみ変更しても左とマスターは変わらない
        settings.setIndividualVolume(0.85, for: .right)
        #expect(settings.masterVolume == 0.45)
        #expect(settings.leftVolume == 0.45)
        #expect(settings.rightVolume == 0.85)

        // 左のみ個別更新
        settings.setIndividualVolume(0.25, for: .left)
        #expect(settings.leftVolume == 0.25)
        #expect(settings.rightVolume == 0.85)

        // 再度同期更新すると左右の個別差が解消される
        settings.setSynchronizedVolume(0.6)
        #expect(settings.masterVolume == 0.6)
        #expect(settings.leftVolume == 0.6)
        #expect(settings.rightVolume == 0.6)

        // 境界値・非有限値のクランプ
        settings.setSynchronizedVolume(1.5)
        #expect(settings.masterVolume == 1.0)
        settings.setIndividualVolume(-0.2, for: .left)
        #expect(settings.leftVolume == 0.0)
        settings.setIndividualVolume(.nan, for: .right)
        #expect(settings.rightVolume == 0.0)
    }
}
