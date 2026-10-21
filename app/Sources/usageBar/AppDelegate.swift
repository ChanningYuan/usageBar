import AppKit
import usageBarCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // .accessory：不在 Dock 显示、不抢焦点、不进 Cmd+Tab
        NSApp.setActivationPolicy(.accessory)
        installApplicationMenu()
        // 应用已保存的外观主题（深色 / 浅色 / 跟随系统）
        ThemeSettings.shared.applyToApp()
        // 首次启动自动登记开机自启（仅一次，之后尊重用户开关）
        if UsageRuntime.allowsSystemChanges { LaunchAtLoginSettings.shared.autoEnableOnce() }
        statusBarController = StatusBarController()
        // 记豆包工作在本机最前面的时段：今日判断「本机用过没」要用（v0.3.48）
        DoubaoWorkForegroundTracker.shared.start()
        if UsageRuntime.isIsolated {
            // A real, independent window makes the actual test app reachable by accessibility
            // tools even when its menu-bar item is hidden behind the camera housing.
            NSApp.setActivationPolicy(.regular)
            if let model = statusBarController?.viewModel {
                ReadStatusWindowController.shared.show(model: model)
            }
        }
    }

    private func installApplicationMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let quit = NSMenuItem(title: UsageRuntime.isIsolated ? "退出独立测试版" : "退出 usageBar",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        appMenu.addItem(quit)
        appItem.submenu = appMenu
        menu.addItem(appItem)

        // TextEditor needs the standard responder-chain actions for Command-A/C/V/X.
        // Without an Edit menu, the diagnostic field accepts typing but these shortcuts do nothing.
        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(NSMenuItem(title: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = editMenu
        menu.addItem(editItem)
        NSApp.mainMenu = menu
    }

    /// 退出前把 mtime 缓存 dump 到磁盘
    func applicationWillTerminate(_ notification: Notification) {
        // 同步等待 cache 写完（确保不丢）
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            await FileMtimeCache.shared.saveToDisk()
            semaphore.signal()
        }
        // 最多等 2 秒（避免卡退出）
        _ = semaphore.wait(timeout: .now() + 2)
    }
}
