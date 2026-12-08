import AppKit
import AudioCTRLCore
import SwiftUI

/// アプリの起動完了後・終了前にコーディネータのライフサイクルを接続するデリゲート。
@MainActor
final class AudioCTRLAppDelegate: NSObject, NSApplicationDelegate {
    var coordinator: AppCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        coordinator?.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.stop()
    }
}

/// メニューバー常駐アプリ `audioCTRL` のエントリポイント。
@main
struct AudioCTRLApp: App {
    @NSApplicationDelegateAdaptor(AudioCTRLAppDelegate.self) private var appDelegate
    @State private var coordinator: AppCoordinator

    init() {
        let coordinator = AppCoordinator()
        _coordinator = State(initialValue: coordinator)
        appDelegate.coordinator = coordinator
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(viewModel: coordinator.viewModel)
        } label: {
            menuBarLabel
        }
        .menuBarExtraStyle(.window)
    }

    /// メニューバー上に表示するアイコン（状態に応じて切り替え）。
    @ViewBuilder
    private var menuBarLabel: some View {
        if coordinator.viewModel.isBypassed {
            Image(systemName: "speaker.slash.fill")
                .accessibilityLabel("audioCTRL (Bypassed)")
        } else {
            switch coordinator.viewModel.settings.mode {
            case .stereo:
                Image(systemName: "hifispeaker.2.fill")
                    .accessibilityLabel("audioCTRL (Stereo)")
            case .windowFollow:
                Image(systemName: "rectangle.split.2x1.fill")
                    .accessibilityLabel("audioCTRL (Follow)")
            }
        }
    }
}
