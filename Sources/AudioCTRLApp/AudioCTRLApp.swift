import AppKit
import AudioCTRLCore
import Observation
import SwiftUI

/// メニューバー常駐アプリ `audioCTRL` のエントリポイント。
@main
enum AudioCTRLMain {
    @MainActor
    private static let appDelegate = AudioCTRLAppDelegate()

    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = appDelegate
        app.run()
    }
}

/// `NSStatusItem` と `NSPopover` を管理し、`AppCoordinator` を駆動するアプリデリゲート。
@MainActor
final class AudioCTRLAppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: AppCoordinator?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let coordinator = AppCoordinator()
        self.coordinator = coordinator

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(
            rootView: MenuBarPopoverView(viewModel: coordinator.viewModel)
        )
        self.popover = popover

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        self.statusItem = statusItem

        coordinator.start()
        observeStatusIcon()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.stop()
    }

    /// ステータスバーアイコンクリック時にポップオーバーを開閉する。
    @objc private func togglePopover(_ sender: Any?) {
        guard let popover, let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    /// ViewModel の状態変化に応じてメニューバーアイコンを更新し続ける。
    private func observeStatusIcon() {
        guard let viewModel = coordinator?.viewModel else { return }

        let (symbolName, description): (String, String) = withObservationTracking {
            if viewModel.isBypassed {
                return ("speaker.slash.fill", "audioCTRL (Bypassed)")
            }
            switch viewModel.settings.mode {
            case .stereo:
                return ("hifispeaker.2.fill", "audioCTRL (Stereo)")
            case .windowFollow:
                return ("rectangle.split.2x1.fill", "audioCTRL (Follow)")
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeStatusIcon()
            }
        }

        if let button = statusItem?.button {
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: description)
            image?.isTemplate = true
            button.image = image
            button.toolTip = description
        }
    }
}
