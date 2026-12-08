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

/// `NSStatusItem` と画面内クランプ付きフローティング Liquid Glass パネルを管理するデリゲート。
@MainActor
final class AudioCTRLAppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: AppCoordinator?
    private var statusItem: NSStatusItem?
    private var panel: NSPanel?
    private var hostingController: NSHostingController<MenuBarPopoverView>?
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?

    private static let panelWidth: CGFloat = 380
    private static let minPanelHeight: CGFloat = 260
    private static let maxPanelHeight: CGFloat = 580
    private static let screenMargin: CGFloat = 12

    func applicationDidFinishLaunching(_ notification: Notification) {
        let coordinator = AppCoordinator()
        self.coordinator = coordinator

        let rootView = MenuBarPopoverView(viewModel: coordinator.viewModel)
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = [.preferredContentSize]
        self.hostingController = hostingController

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 420),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .transient,
        ]
        panel.contentViewController = hostingController
        self.panel = panel

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePanel(_:))
        }
        self.statusItem = statusItem

        coordinator.start()
        observeUIState()

        if CommandLine.arguments.contains("--show-panel") {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                self?.showPanel()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeEventMonitors()
        coordinator?.stop()
    }

    /// ステータスバーアイコンクリック時にフローティングパネルを開閉する。
    @objc private func togglePanel(_ sender: Any?) {
        guard let panel else { return }
        if panel.isVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        guard let panel else { return }
        coordinator?.isPanelVisible = true
        coordinator?.refreshActiveApps()
        positionPanelWithinScreen()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        installEventMonitors()
    }

    private func hidePanel() {
        coordinator?.isPanelVisible = false
        panel?.orderOut(nil)
        removeEventMonitors()
    }

    /// ボタン座標と画面の `visibleFrame` をもとに、絶対に画面外へ出ない位置へパネルを配置する。
    private func positionPanelWithinScreen() {
        guard let panel, let hostingController else { return }

        let fitting = hostingController.sizeThatFits(
            in: NSSize(width: Self.panelWidth, height: Self.maxPanelHeight)
        )
        let panelHeight = min(max(fitting.height, Self.minPanelHeight), Self.maxPanelHeight)
        let panelSize = NSSize(width: Self.panelWidth, height: panelHeight)

        let buttonScreenRect: NSRect? = {
            guard let button = statusItem?.button,
                  let buttonWindow = button.window,
                  buttonWindow.isVisible else {
                return nil
            }
            let rectInWindow = button.convert(button.bounds, to: nil)
            return buttonWindow.convertToScreen(rectInWindow)
        }()

        // メニューバー整理ツール等がアイコンを画面外へ退避している場合はマウスカーソルのある画面を使う
        let validButtonScreen: (screen: NSScreen, rect: NSRect)? = {
            guard let rect = buttonScreenRect, rect.width > 0 else { return nil }
            let center = NSPoint(x: rect.midX, y: rect.midY)
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) else {
                return nil
            }
            // 本物のメニューバー領域 (visibleFrame.maxY 以上かつ screen.frame.maxY 以下) にあるか確認
            guard rect.midY >= screen.visibleFrame.maxY - 4 && rect.midY <= screen.frame.maxY else {
                return nil
            }
            return (screen, rect)
        }()

        let targetScreen: NSScreen? = validButtonScreen?.screen
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        let visibleFrame = targetScreen?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let desiredX: CGFloat
        if let valid = validButtonScreen {
            desiredX = valid.rect.midX - (panelSize.width / 2.0)
        } else {
            desiredX = visibleFrame.maxX - panelSize.width - Self.screenMargin
        }

        let minX = visibleFrame.minX + Self.screenMargin
        let maxX = max(minX, visibleFrame.maxX - panelSize.width - Self.screenMargin)
        let clampedX = min(max(desiredX, minX), maxX)

        let desiredY = visibleFrame.maxY - panelSize.height - 8.0
        let minY = visibleFrame.minY + Self.screenMargin
        let maxY = max(minY, visibleFrame.maxY - panelSize.height - 8.0)
        let clampedY = min(max(desiredY, minY), maxY)

        panel.setFrame(
            NSRect(origin: NSPoint(x: clampedX, y: clampedY), size: panelSize),
            display: true
        )
    }

    private func installEventMonitors() {
        removeEventMonitors()

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                let mouseLocation = NSEvent.mouseLocation
                if !panel.frame.contains(mouseLocation) {
                    self.hidePanel()
                }
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Escape キー (keyCode 53) で閉じる
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in
                    self?.hidePanel()
                }
                return nil
            }
            return event
        }
    }

    private func removeEventMonitors() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    /// ViewModel の状態変化に応じてアイコンとパネル高さを同期更新する。
    private func observeUIState() {
        guard let viewModel = coordinator?.viewModel else { return }

        let (symbolName, description, _, _, _): (String, String, Bool, Bool, Int) = withObservationTracking {
            let bypass = viewModel.isBypassed
            let mode = viewModel.settings.mode
            let showingSettings = viewModel.isShowingSettings
            let appCount = viewModel.activeApps.count

            let iconInfo: (String, String) = if bypass {
                ("speaker.slash.fill", "audioCTRL (Bypassed)")
            } else {
                switch mode {
                case .stereo:
                    ("hifispeaker.2.fill", "audioCTRL (Stereo)")
                case .windowFollow:
                    ("rectangle.split.2x1.fill", "audioCTRL (Follow)")
                }
            }
            return (iconInfo.0, iconInfo.1, bypass, showingSettings, appCount)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeUIState()
            }
        }

        if let button = statusItem?.button {
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: description)
            image?.isTemplate = true
            button.image = image
            button.toolTip = description
        }

        if panel?.isVisible == true {
            positionPanelWithinScreen()
        }
    }
}
