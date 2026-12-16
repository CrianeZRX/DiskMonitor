import SwiftUI
import ServiceManagement
import UserNotifications

struct SettingsView: View {
    @ObservedObject var monitor: DiskMonitor
    @ObservedObject private var ai = AIConfig.shared
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    private let intervals: [(String, Double)] = [
        ("30 秒", 30), ("1 分钟", 60), ("5 分钟", 300), ("15 分钟", 900), ("30 分钟", 1800), ("1 小时", 3600)]
    private let repeats: [(String, Double)] = [
        ("不重复", 0), ("每 15 分钟", 15), ("每 30 分钟", 30), ("每 1 小时", 60), ("每 4 小时", 240), ("每天", 1440)]

    var body: some View {
        Form {
            Section {
                ForEach(monitor.volumes) { v in
                    RuleRow(title: v.name,
                            subtitle: "\(v.path) · 已用 \(Fmt.percent(v.usedPercent)) · 剩余 \(Fmt.bytes(v.available))",
                            rule: ruleBinding(v.path, name: v.name))
                }
                ForEach(unmountedRules) { r in
                    RuleRow(title: r.name, subtitle: "\(r.path) · 当前未挂载",
                            rule: ruleBinding(r.path, name: r.name),
                            onDelete: { monitor.config.rules[r.path] = nil })
                }
            } header: {
                Text("监控的磁盘")
            } footer: {
                Text("勾选要监控的磁盘，并设置报警条件：「已用 ≥ X%」或「剩余 ≤ X GB」。剩余空间按实际可用计算（不含可清除空间），与 df 一致。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("检查与提醒") {
                Picker("检查间隔", selection: $monitor.config.intervalSeconds) {
                    ForEach(intervals, id: \.1) { Text($0.0).tag($0.1) }
                }
                Picker("持续超限时重复提醒", selection: $monitor.config.repeatMinutes) {
                    ForEach(repeats, id: \.1) { Text($0.0).tag($0.1) }
                }
                Toggle("恢复到阈值以下时通知", isOn: $monitor.config.notifyRecovery)
                Toggle("报警时同时弹出对话框（更醒目）", isOn: $monitor.config.showDialog)
                Toggle("菜单栏显示最高使用率", isOn: $monitor.config.showPercentInMenuBar)
                Toggle("登录时自动启动", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in setLaunchAtLogin(on) }
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
            }

            Section {
                ForEach(AIEngine.allCases) { e in
                    AIPathRow(engine: e, path: e == .claude ? $ai.settings.claudePath : $ai.settings.codexPath)
                }
                Picker("网络代理", selection: $ai.settings.proxyMode) {
                    ForEach(ProxyMode.allCases) { Text($0.label).tag($0) }
                }
                if ai.settings.proxyMode == .custom {
                    TextField("代理地址", text: $ai.settings.proxyURL, prompt: Text("http://127.0.0.1:7890"))
                } else if ai.settings.proxyMode == .system {
                    Text("当前系统代理：\(ProxyResolver.url(for: ai.settings) ?? "未开启")")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("AI 深入分析（可选）")
            } footer: {
                Text("在「清理建议」里调用本机已登录的 Claude Code 或 Codex。它们只能做只读检查：Claude Code 仅允许读取文件和 du/ls/stat/df，Codex 运行在只读沙盒中。发给 AI 的是目录路径和大小，不含文件内容；真正的删除只在你勾选并确认后由本 App 执行。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("系统通知") {
                HStack {
                    Text(statusText)
                    Spacer()
                    Button("发送测试通知") { monitor.sendTestNotification() }
                    Button("打开通知设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 600)
        .frame(minHeight: 460)
        .task { await monitor.refreshNotificationStatus() }
    }

    private var unmountedRules: [VolumeRule] {
        let mounted = Set(monitor.volumes.map(\.path))
        return monitor.config.rules.values
            .filter { !mounted.contains($0.path) }
            .sorted { $0.path < $1.path }
    }

    private func ruleBinding(_ path: String, name: String) -> Binding<VolumeRule> {
        Binding(
            get: { monitor.config.rules[path]
                ?? VolumeRule(path: path, name: name, enabled: false, mode: .usedPercent, value: 90) },
            set: { monitor.config.rules[path] = $0 })
    }

    private var statusText: String {
        switch monitor.notificationStatus {
        case .authorized, .provisional, .ephemeral: return "✅ 通知已允许"
        case .denied: return "⚠️ 通知被关闭，请在系统设置中允许"
        default: return "尚未授权通知"
        }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = "设置失败：\(error.localizedDescription)（建议先把 App 拷到「应用程序」文件夹）"
        }
    }
}

private struct AIPathRow: View {
    let engine: AIEngine
    @Binding var path: String
    @State private var detected: String?

    var body: some View {
        LabeledContent(engine.name) {
            HStack(spacing: 6) {
                TextField("", text: $path,
                          prompt: Text(detected.map { "自动：\(FS.abbreviate($0))" } ?? "未找到，可手动指定"))
                    .textFieldStyle(.roundedBorder)
                Button("选择…") { choose() }
            }
        }
        .task { detected = engine.detect() }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.message = "选择 \(engine.name) 的可执行文件"
        if panel.runModal() == .OK, let url = panel.url { path = url.path }
    }
}

private struct RuleRow: View {
    let title: String
    let subtitle: String
    @Binding var rule: VolumeRule
    var onDelete: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            Toggle(isOn: $rule.enabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            Spacer()
            Group {
                Picker("", selection: Binding(
                    get: { rule.mode },
                    set: { rule.mode = $0; rule.value = $0.defaultValue })) {
                    ForEach(ThresholdMode.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .frame(width: 80)
                TextField("", value: Binding(
                    get: { rule.value },
                    set: { rule.value = min(max($0, 0), rule.mode.maxValue) }),
                    format: .number)
                    .frame(width: 60)
                    .multilineTextAlignment(.trailing)
                Text(rule.mode.unit).frame(width: 24, alignment: .leading)
            }
            .opacity(rule.enabled ? 1 : 0.45)
            if let onDelete {
                Button(action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("删除这条规则")
            }
        }
    }
}
