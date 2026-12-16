import AppKit
import SwiftUI

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private static var delegate: AppDelegate?

    static func main() {
        signal(SIGPIPE, SIG_IGN)   // 子进程（AI 工具）提前退出时，写管道不应让本 App 崩溃
        if CommandLineTools.handle(CommandLine.arguments) { return }
        let app = NSApplication.shared
        let d = AppDelegate()
        delegate = d
        app.delegate = d
        app.setActivationPolicy(.accessory)   // 无 Dock 图标
        app.run()
    }

    private var statusItem: NSStatusItem!
    private var currentIcon = ""
    private var settingsWindow: NSWindow?
    private var analyzerWindows: [String: (window: NSWindow, model: DiskAnalyzer)] = [:]
    private var cleanupWindow: (window: NSWindow, model: CleanupModel)?
    private let monitor = DiskMonitor.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        monitor.onUpdate = { [weak self] in self?.updateStatusItem() }
        monitor.start()
        updateStatusItem()

        if monitor.isFirstLaunch { openSettings() }
        // open DiskMonitor.app --args --show-cleanup：启动后直接打开清理建议
        if CommandLine.arguments.contains("--show-cleanup") { openCleanup(scanSummary: nil) }
        // --render-cleanup <输出.png>：打开清理建议，检查完成后把窗口渲染成图片并退出（用于排查界面问题）
        if let i = CommandLine.arguments.firstIndex(of: "--render-cleanup"), i + 1 < CommandLine.arguments.count {
            renderCleanup(to: CommandLine.arguments[i + 1])
        }
    }

    // MARK: - 状态栏

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let warn = !monitor.alerting.isEmpty
        let icon = warn ? "exclamationmark.triangle.fill" : "internaldrive"
        if icon != currentIcon {
            let img = NSImage(systemSymbolName: icon, accessibilityDescription: "磁盘监控")
            img?.isTemplate = true
            button.image = img
            button.imagePosition = .imageLeading
            currentIcon = icon
        }
        var title = ""
        if monitor.config.showPercentInMenuBar, let p = monitor.headlinePercent {
            title = " \(Int(p.rounded()))%"
        }
        if button.title != title { button.title = title }
        let tip = warn ? "磁盘空间预警：\(monitor.alerting.count) 块磁盘超出阈值" : "磁盘监控：一切正常"
        if button.toolTip != tip { button.toolTip = tip }
    }

    // 菜单只在打开时构建，平时不占用任何绘制资源
    func menuNeedsUpdate(_ menu: NSMenu) {
        monitor.refresh()
        menu.removeAllItems()

        let header = NSMenuItem()
        let time = monitor.lastCheck.map { $0.formatted(date: .omitted, time: .standard) } ?? "-"
        header.attributedTitle = NSAttributedString(
            string: "点击磁盘查看空间占用 · 更新于 \(time)",
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium),
                         .foregroundColor: NSColor.secondaryLabelColor])
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        for v in monitor.volumes {
            let item = NSMenuItem()
            let row = VolumeRowView(info: v, rule: monitor.config.rules[v.path],
                                    alerting: monitor.alerting.contains(v.path))
            row.onClick = { [weak self] in self?.openAnalyzer(for: v) }
            item.view = row
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(makeItem("清理建议…", #selector(openCleanupFromMenu), "k"))
        menu.addItem(makeItem("立即检查", #selector(checkNow), "r"))
        menu.addItem(makeItem("设置…", #selector(openSettings), ","))
        menu.addItem(.separator())
        menu.addItem(makeItem("退出磁盘监控", #selector(quit), "q"))
    }

    private func makeItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func checkNow() { monitor.refresh() }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - 设置窗口（按需创建，关闭即释放）

    @objc func openSettings() {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(monitor: monitor))
            let w = NSWindow(contentViewController: host)
            w.title = "磁盘监控 设置"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: - 磁盘占用分析窗口（每块磁盘一个，关闭即停止扫描并释放内存）

    func openAnalyzer(for volume: VolumeInfo) {
        if let existing = analyzerWindows[volume.path] {
            NSApp.activate(ignoringOtherApps: true)
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        let model = DiskAnalyzer(volume: volume)
        let host = NSHostingController(rootView: AnalyzerView(model: model))
        let w = NSWindow(contentViewController: host)
        w.title = "磁盘占用分析 · \(volume.name)"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setContentSize(NSSize(width: 780, height: 640))
        w.center()
        analyzerWindows[volume.path] = (w, model)
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        if !model.showPermissionCard { model.start() }
    }

    // MARK: - 清理建议窗口（全局一个，关闭即停止检查/AI 分析并释放）

    @objc private func openCleanupFromMenu() {
        // 如果系统盘的占用分析已经扫描完，把结果交给 AI 参考
        let summary = analyzerWindows["/"]?.model.scanSummary()
        openCleanup(scanSummary: summary)
    }

    func openCleanup(scanSummary: String?) {
        if let existing = cleanupWindow {
            if let scanSummary { existing.model.scanSummary = scanSummary }
            NSApp.activate(ignoringOtherApps: true)
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        let model = CleanupModel()
        model.scanSummary = scanSummary
        let host = NSHostingController(rootView: CleanupView(model: model))
        let w = NSWindow(contentViewController: host)
        w.title = "清理建议 · 系统盘"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setContentSize(NSSize(width: 820, height: 680))
        w.center()
        cleanupWindow = (w, model)
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        model.scan()
    }

    private func renderCleanup(to path: String) {
        openCleanup(scanSummary: nil)
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard let c = self.cleanupWindow, !c.model.isScanning, !c.model.candidates.isEmpty else { return }
                timer.invalidate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    MainActor.assumeIsolated {
                        if let view = c.window.contentView,
                           let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?
                                .write(to: URL(fileURLWithPath: path))
                        }
                        NSApp.terminate(nil)
                    }
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if let c = cleanupWindow, c.window === window {
            c.model.cancel()
            DispatchQueue.main.async { [weak self] in self?.cleanupWindow = nil }
        } else if window === settingsWindow {
            DispatchQueue.main.async { [weak self] in self?.settingsWindow = nil }
        } else if let entry = analyzerWindows.first(where: { $0.value.window === window }) {
            entry.value.model.cancel()
            DispatchQueue.main.async { [weak self] in self?.analyzerWindows[entry.key] = nil }
        }
    }
}
