import AppKit
import Darwin
import Foundation
import os

/// 現在再生中のメディア情報。
public struct NowPlayingInfo: @unchecked Sendable, Equatable {
    /// 再生元アプリケーションの Bundle Identifier。
    public let bundleID: String?
    /// トラック名またはメディアタイトル。
    public let title: String
    /// アーティスト名またはチャンネル名。
    public let artist: String?
    /// アートワーク画像。
    public let artwork: NSImage?
    /// 再生中かどうか（再生レート > 0）。
    public let isPlaying: Bool

    private let artworkData: Data?

    /// Now Playing 情報を初期化する。
    public init(
        bundleID: String?,
        title: String,
        artist: String?,
        artwork: NSImage?,
        artworkData: Data? = nil,
        isPlaying: Bool
    ) {
        self.bundleID = bundleID
        self.title = title
        self.artist = artist
        self.artwork = artwork
        self.artworkData = artworkData
        self.isPlaying = isPlaying
    }

    public static func == (lhs: NowPlayingInfo, rhs: NowPlayingInfo) -> Bool {
        lhs.bundleID == rhs.bundleID
            && lhs.title == rhs.title
            && lhs.artist == rhs.artist
            && lhs.isPlaying == rhs.isPlaying
            && lhs.artworkData == rhs.artworkData
            && (lhs.artwork != nil) == (rhs.artwork != nil)
    }
}

/// `Sendable` 境界を安全に越えるための生データペイロード。
private struct RawNowPlayingPayload: Sendable {
    let bundleID: String?
    let title: String
    let artist: String?
    let artworkData: Data?
    let isPlaying: Bool
}

/// `MediaRemote.framework` を動的ロードして Now Playing 情報を取得するブリッジ。
private final class MediaRemoteBridge: @unchecked Sendable {
    static let shared = MediaRemoteBridge()

    private typealias GetNowPlayingInfoFn = @convention(c) (
        DispatchQueue,
        @escaping @convention(block) @Sendable (CFDictionary?) -> Void
    ) -> Void

    private typealias GetNowPlayingClientFn = @convention(c) (
        DispatchQueue,
        @escaping @convention(block) @Sendable (UnsafeRawPointer?) -> Void
    ) -> Void

    private typealias GetClientBundleIdentifierFn = @convention(c) (
        UnsafeRawPointer
    ) -> Unmanaged<CFString>?

    private let handle: UnsafeMutableRawPointer
    private let getNowPlayingInfo: GetNowPlayingInfoFn
    private let getNowPlayingClient: GetNowPlayingClientFn?
    private let getClientBundleIdentifier: GetClientBundleIdentifierFn?

    private let titleKey: String
    private let artistKey: String
    private let albumKey: String
    private let artworkDataKey: String
    private let playbackRateKey: String

    private let callbackQueue = DispatchQueue(
        label: "com.audioctrl.media-remote",
        qos: .utility
    )

    private init?() {
        let frameworkPath = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        guard let handle = dlopen(frameworkPath, RTLD_LAZY) else {
            return nil
        }

        guard let infoSym = dlsym(handle, "MRMediaRemoteGetNowPlayingInfo") else {
            dlclose(handle)
            return nil
        }

        self.handle = handle
        self.getNowPlayingInfo = unsafeBitCast(infoSym, to: GetNowPlayingInfoFn.self)

        if let clientSym = dlsym(handle, "MRMediaRemoteGetNowPlayingClient"),
           let bundleSym = dlsym(handle, "MRNowPlayingClientGetBundleIdentifier") {
            self.getNowPlayingClient = unsafeBitCast(clientSym, to: GetNowPlayingClientFn.self)
            self.getClientBundleIdentifier = unsafeBitCast(bundleSym, to: GetClientBundleIdentifierFn.self)
        } else {
            self.getNowPlayingClient = nil
            self.getClientBundleIdentifier = nil
        }

        self.titleKey = Self.resolveStringConstant(
            handle: handle,
            symbol: "kMRMediaRemoteNowPlayingInfoTitle",
            fallback: "kMRMediaRemoteNowPlayingInfoTitle"
        )
        self.artistKey = Self.resolveStringConstant(
            handle: handle,
            symbol: "kMRMediaRemoteNowPlayingInfoArtist",
            fallback: "kMRMediaRemoteNowPlayingInfoArtist"
        )
        self.albumKey = Self.resolveStringConstant(
            handle: handle,
            symbol: "kMRMediaRemoteNowPlayingInfoAlbum",
            fallback: "kMRMediaRemoteNowPlayingInfoAlbum"
        )
        self.artworkDataKey = Self.resolveStringConstant(
            handle: handle,
            symbol: "kMRMediaRemoteNowPlayingInfoArtworkData",
            fallback: "kMRMediaRemoteNowPlayingInfoArtworkData"
        )
        self.playbackRateKey = Self.resolveStringConstant(
            handle: handle,
            symbol: "kMRMediaRemoteNowPlayingInfoPlaybackRate",
            fallback: "kMRMediaRemoteNowPlayingInfoPlaybackRate"
        )
    }

    /// 現在の再生情報とクライアント Bundle ID を非同期に取得する。
    func fetchNowPlaying(completion: @escaping @Sendable (RawNowPlayingPayload?) -> Void) {
        let group = DispatchGroup()
        let collected = OSAllocatedUnfairLock<CollectedData>(initialState: CollectedData())

        group.enter()
        getNowPlayingInfo(callbackQueue) { [titleKey, artistKey, albumKey, artworkDataKey, playbackRateKey] cfDict in
            defer { group.leave() }
            guard let dict = cfDict as? [String: Any] else { return }

            let rawTitle = (dict[titleKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let title = rawTitle, !title.isEmpty else { return }

            let rawArtist = (dict[artistKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawAlbum = (dict[albumKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let artist: String? = if let rawArtist, !rawArtist.isEmpty {
                rawArtist
            } else if let rawAlbum, !rawAlbum.isEmpty {
                rawAlbum
            } else {
                nil
            }

            let artworkData = dict[artworkDataKey] as? Data
            let playbackRate = (dict[playbackRateKey] as? NSNumber)?.doubleValue ?? 0.0

            collected.withLock { state in
                state.title = title
                state.artist = artist
                state.artworkData = artworkData
                state.isPlaying = playbackRate > 0.0
            }
        }

        if let getNowPlayingClient, let getClientBundleIdentifier {
            group.enter()
            getNowPlayingClient(callbackQueue) { clientPtr in
                defer { group.leave() }
                guard let clientPtr,
                      let bundleUnmanaged = getClientBundleIdentifier(clientPtr) else {
                    return
                }
                let bundleID = bundleUnmanaged.takeUnretainedValue() as String
                if !bundleID.isEmpty {
                    collected.withLock { state in
                        state.bundleID = bundleID
                    }
                }
            }
        }

        group.notify(queue: callbackQueue) {
            let result = collected.withLock { state -> RawNowPlayingPayload? in
                guard let title = state.title else { return nil }
                return RawNowPlayingPayload(
                    bundleID: state.bundleID,
                    title: title,
                    artist: state.artist,
                    artworkData: state.artworkData,
                    isPlaying: state.isPlaying
                )
            }
            completion(result)
        }
    }

    private struct CollectedData: Sendable {
        var bundleID: String?
        var title: String?
        var artist: String?
        var artworkData: Data?
        var isPlaying = false
    }

    private static func resolveStringConstant(
        handle: UnsafeMutableRawPointer,
        symbol: String,
        fallback: String
    ) -> String {
        guard let symPtr = dlsym(handle, symbol) else {
            return fallback
        }
        let cfStringPtr = symPtr.assumingMemoryBound(to: Unmanaged<CFString>?.self)
        return cfStringPtr.pointee?.takeUnretainedValue() as String? ?? fallback
    }
}

/// MediaRemote を 1.5 秒間隔でポーリングし、Now Playing 情報の変化を通知するモニター。
@MainActor
public final class NowPlayingMonitor {
    /// 最新の Now Playing 情報（再生情報がない場合は `nil`）。
    public private(set) var currentInfo: NowPlayingInfo?

    /// Now Playing 情報に変化があった際に呼び出されるコールバック。
    public var onNowPlayingChanged: (@MainActor (NowPlayingInfo?) -> Void)?

    private var pollingTask: Task<Void, Never>?
    private var isRunning = false
    private var refreshGeneration: UInt64 = 0
    private var consecutiveNilCount = 0

    /// ポーリング間隔（通常 1.5秒、連続取得不可時は 15秒、長期未対応時は 60秒へバックオフ）。
    private static let activePollingInterval: Duration = .milliseconds(1500)
    private static let idlePollingInterval: Duration = .seconds(15)
    private static let unavailablePollingInterval: Duration = .seconds(60)

    /// モニターを初期化する。
    public init(onNowPlayingChanged: (@MainActor (NowPlayingInfo?) -> Void)? = nil) {
        self.onNowPlayingChanged = onNowPlayingChanged
    }

    isolated deinit {
        pollingTask?.cancel()
    }

    /// 1.5 秒間隔のポーリング監視を開始する。
    public func start() {
        guard !isRunning else { return }
        isRunning = true

        refresh()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                let nilCount = self?.consecutiveNilCount ?? 0
                let interval: Duration = if nilCount >= 10 {
                    Self.unavailablePollingInterval
                } else if nilCount >= 4 {
                    Self.idlePollingInterval
                } else {
                    Self.activePollingInterval
                }
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, self.isRunning else { break }
                self.refresh()
            }
        }
    }

    /// ポーリング監視を停止する。
    public func stop() {
        guard isRunning else { return }
        isRunning = false
        pollingTask?.cancel()
        pollingTask = nil
    }

    /// 現在の Now Playing 情報を即座に再取得し、変化があれば通知する。
    public func refresh() {
        guard let bridge = MediaRemoteBridge.shared else {
            publishIfChanged(nil)
            return
        }

        refreshGeneration &+= 1
        let generation = refreshGeneration

        bridge.fetchNowPlaying { [weak self] payload in
            Task { @MainActor [weak self] in
                guard let self, self.refreshGeneration == generation else { return }
                self.applyPayload(payload)
            }
        }
    }

    private func applyPayload(_ payload: RawNowPlayingPayload?) {
        guard let payload else {
            consecutiveNilCount = min(consecutiveNilCount + 1, 100)
            publishIfChanged(nil)
            return
        }
        consecutiveNilCount = 0
        let artwork = payload.artworkData.flatMap { NSImage(data: $0) }
        let info = NowPlayingInfo(
            bundleID: payload.bundleID,
            title: payload.title,
            artist: payload.artist,
            artwork: artwork,
            artworkData: payload.artworkData,
            isPlaying: payload.isPlaying
        )
        publishIfChanged(info)
    }

    private func publishIfChanged(_ newInfo: NowPlayingInfo?) {
        guard newInfo != currentInfo else { return }
        currentInfo = newInfo
        onNowPlayingChanged?(newInfo)
    }
}
