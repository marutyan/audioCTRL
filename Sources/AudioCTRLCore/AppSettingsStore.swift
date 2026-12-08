import Foundation

/// `AudioSettings` を JSON ファイルへ永続化するアクター。
public actor AppSettingsStore {
    /// 設定ファイルを保存・読み込みする対象 URL。
    public let fileURL: URL

    /// 保存先 URL を指定してストアを初期化する。
    public init(fileURL: URL = AppSettingsStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    /// 既定の設定ファイル保存先 URL（Application Support 配下）を返す。
    public static func defaultFileURL() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("AudioCTRL", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)
    }

    /// 設定ファイルを読み込む。ファイルが存在しない場合は既定値を返す。
    public func load() throws -> AudioSettings {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return AudioSettings()
        }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        return try decoder.decode(AudioSettings.self, from: data)
    }

    /// 設定を JSON 形式でアトミックに保存する。親ディレクトリが存在しない場合は作成する。
    public func save(_ settings: AudioSettings) throws {
        let directory = fileURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        try data.write(to: fileURL, options: [.atomic])
    }

    /// 設定を既定値に戻して保存し、その既定値を返す。
    @discardableResult
    public func reset() throws -> AudioSettings {
        let defaults = AudioSettings()
        try save(defaults)
        return defaults
    }
}
