import AppKit
import SwiftUI

final class MacAppDelegate: NSObject, NSApplicationDelegate {
    @MainActor var openDashboardAction: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            ServerManager.shared.startServer()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            StageWindowController.shared.closeStage()
            ServerManager.shared.stopServerSynchronously()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated {
            reopenDashboardWindow(in: sender)
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep running when Dashboard is closed so an active Stage window or iPad sync session is never interrupted;
        // clicking the Dock icon reliably reopens the Dashboard via applicationShouldHandleReopen.
        false
    }

    @MainActor
    private func reopenDashboardWindow(in app: NSApplication) {
        if let dashboardWindow = app.windows.first(where: { win in
            let idMatch = win.identifier?.rawValue.contains("dashboard") == true
            let titleMatch = win.title == "SlidePad Mac 控制台"
            return idMatch || titleMatch
        }) {
            if dashboardWindow.isMiniaturized {
                dashboardWindow.deminiaturize(nil)
            }
            dashboardWindow.makeKeyAndOrderFront(nil)
        } else {
            openDashboardAction?()
        }
        app.activate(ignoringOtherApps: true)
    }
}

@main
struct SlidePadMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) var appDelegate
    @StateObject private var manager = ServerManager.shared
    @StateObject private var stageController = StageWindowController.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("SlidePad Mac 控制台", id: "dashboard") {
            MainDashboardView(manager: manager, stageController: stageController)
                .onAppear {
                    appDelegate.openDashboardAction = {
                        openWindow(id: "dashboard")
                    }
                }
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandMenu("演示") {
                Button("打开 4K 投屏大屏窗口") {
                    stageController.openStage(url: manager.stageURL)
                }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(!manager.isRunning)

                Button("全屏投到外接显示器") {
                    stageController.sendToExternalScreen(url: manager.stageURL)
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!manager.isRunning)

                Button(stageController.isExternalBorderless ? "退出外接无边框全屏" : "切换大屏全屏") {
                    if stageController.isExternalBorderless {
                        stageController.restoreWindowedMode()
                    } else {
                        stageController.toggleStageFullscreen(url: manager.stageURL)
                    }
                }
                .keyboardShortcut("f", modifiers: [.command, .control])
                .disabled(!manager.isRunning && !stageController.isWindowVisible)

                if stageController.isWindowVisible {
                    Button("关闭投屏大屏窗口") {
                        stageController.closeStage()
                    }
                }

                Divider()

                Button("黑屏暂停 / 恢复") {
                    manager.toggleBlankMode("black")
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(!manager.isRunning)

                Divider()

                Button("更换课件目录…") {
                    NSApp.activate(ignoringOtherApps: true)
                    manager.pickDirectoryPanel()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("刷新课件目录") {
                    manager.refreshDirectory()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!manager.isRunning)

                Button("重启同步服务") {
                    manager.startServer()
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }
    }
}
