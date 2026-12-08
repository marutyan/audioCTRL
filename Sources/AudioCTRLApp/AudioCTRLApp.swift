import AudioCTRLCore
import SwiftUI

/// メニューバー常駐アプリ `audioCTRL` のエントリポイント。
@main
struct AudioCTRLApp: App {
    @State private var coordinator: AppCoordinator

    init() {
        let coordinator = AppCoordinator()
        coordinator.start()
        _coordinator = State(initialValue: coordinator)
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
