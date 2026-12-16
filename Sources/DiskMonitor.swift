import AppKit
import UserNotifications

/// 核心逻辑：定时读取磁盘容量、判断阈值、发送提醒。
/// 资源占用：一个带 tolerance 的低频 Timer + 挂载/卸载/唤醒事件，无轮询线程。
@MainActor
final class DiskMonitor: NSObject, ObservableObject {
    static let shared = DiskMonitor()

    @Published private(set) var volumes: [VolumeInfo] = []
    @Published private(set) var alerting: Set<String> = []
    @Published private(set) var lastCheck: Date?
    @Published private(set) var notificationStatus: UNAuthorizationStatus = .notDetermined
    @Published var config: AppConfig {
        didSet { configChanged(from: oldValue) }
    }

    /// 状态变化时通知菜单栏刷新
    var onUpdate: (@MainActor () -> Void)?
    private(set) var isFirstLaunch = false

    private var timer: Timer?
    private var lastAlert: [String: Date] = [:]
    private var pendingEvaluate: DispatchWorkItem?
    private static let configKey = "DiskMonitor.config.v1"

    override init() {
        if let data = UserDefaults.standard.data(forKey: Self.configKey),
           let c = try? JSONDecoder().decode(AppConfig.self, from: data) {
            config = c
        } else {
            config = AppConfig()
            isFirstLaunch = true
        }
        super.init()
    }

    func start() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            await refreshNotificationStatus()
        }

        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification,
                     NSWorkspace.didUnmountNotification,
                     NSWorkspace.didWakeNotification] {
            ws.addObserver(self, selector: #selector(systemEvent(_:)), name: name, object: nil)
        }
        refresh()
        restartTimer()
    }

    @objc private func systemEvent(_ n: Notification) { refresh() }

    // MARK: - 检查

    func refresh() {
        volumes = Self.readVolumes()
        lastCheck = Date()

        // 新出现的磁盘：建立默认规则（仅系统盘默认开启）
        var rules = config.rules
        var changed = false
        for v in volumes where rules[v.path] == nil {
            rules[v.path] = VolumeRule(path: v.path, name: v.name, enabled: v.path == "/",
                                       mode: .usedPercent, value: 90)
            changed = true
        }
        if changed { config.rules = rules }
        evaluate()
    }

    func evaluate() {
        var nowAlerting = Set<String>()
        for v in volumes {
            guard let r = config.rules[v.path], r.enabled else {
                lastAlert[v.path] = nil
                continue
            }
            if r.isTriggered(by: v) {
                nowAlerting.insert(v.path)
                let due: Bool
                if !alerting.contains(v.path) {
                    due = true
                } else if config.repeatMinutes > 0, let last = lastAlert[v.path] {
                    due = Date().timeIntervalSince(last) >= config.repeatMinutes * 60
                } else {
                    due = false
                }
                if due {
                    lastAlert[v.path] = Date()
                    sendAlert(v, r)
                }
            } else if alerting.contains(v.path) {
                lastAlert[v.path] = nil
                if config.notifyRecovery {
                    notify(title: "磁盘空间已恢复：\(v.name)",
                           body: "当前已用 \(Fmt.percent(v.usedPercent))，剩余 \(Fmt.bytes(v.available))。")
                }
            }
        }
        if nowAlerting != alerting { alerting = nowAlerting }
        onUpdate?()
    }

    /// 菜单栏上显示的数字：被监控磁盘中最高的使用率（没有被监控的磁盘时取系统盘）
    var headlinePercent: Double? {
        let monitored = volumes.filter { config.rules[$0.path]?.enabled == true }
        let pool = monitored.isEmpty ? volumes.filter { $0.path == "/" } : monitored
        return pool.map(\.usedPercent).max()
    }

    static func readVolumes() -> [VolumeInfo] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeLocalizedNameKey,
                                      .volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                         options: [.skipHiddenVolumes]) ?? []
        var seen = Set<String>()
        return urls.compactMap { url in
            guard let rv = try? url.resourceValues(forKeys: Set(keys)),
                  let total = rv.volumeTotalCapacity, total > 0,
                  let avail = rv.volumeAvailableCapacity else { return nil }
            let path = url.path
            guard seen.insert(path).inserted else { return nil }
            let name = path == "/" ? "系统盘" : (rv.volumeLocalizedName ?? rv.volumeName ?? path)
            return VolumeInfo(path: path, name: name, total: Int64(total), available: Int64(avail))
        }
    }

    // MARK: - 配置

    private func configChanged(from old: AppConfig) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Self.configKey)
        }
        if old.intervalSeconds != config.intervalSeconds { restartTimer() }
        if old.rules != config.rules || old.repeatMinutes != config.repeatMinutes {
            // 防抖：用户修改阈值时稍后再判断，避免输入过程中误报
            pendingEvaluate?.cancel()
            let work = DispatchWorkItem { MainActor.assumeIsolated { DiskMonitor.shared.evaluate() } }
            pendingEvaluate = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
        }
        onUpdate?()
    }

    private func restartTimer() {
        timer?.invalidate()
        let interval = max(10, config.intervalSeconds)
        let t = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { DiskMonitor.shared.refresh() }
        }
        t.tolerance = interval * 0.2   // 允许系统合并唤醒，降低能耗
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: - 通知

    private func sendAlert(_ v: VolumeInfo, _ r: VolumeRule) {
        let title = "磁盘空间预警：\(v.name)"
        let body = "已用 \(Fmt.percent(v.usedPercent))（\(Fmt.bytes(v.used)) / \(Fmt.bytes(v.total))），剩余 \(Fmt.bytes(v.available))。\n触发条件：\(r.conditionText)"
        notify(title: title, body: body)
        if config.showDialog {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    NSApp.activate(ignoringOtherApps: true)
                    let a = NSAlert()
                    a.alertStyle = .warning
                    a.messageText = title
                    a.informativeText = body
                    a.addButton(withTitle: "知道了")
                    a.runModal()
                }
            }
        }
    }

    func notify(title: String, body: String) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil)
        UNUserNotificationCenter.current().add(req) { error in
            Self.log("\(title) | \(body.replacingOccurrences(of: "\n", with: " "))"
                     + (error.map { " | 通知投递失败：\($0.localizedDescription)" } ?? ""))
        }
    }

    /// 报警历史：~/Library/Logs/DiskMonitor.log（仅在报警/恢复时写入一行）
    nonisolated static func log(_ line: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiskMonitor.log")
        let stamp = Date().formatted(date: .numeric, time: .standard)
        let data = Data("[\(stamp)] \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    func sendTestNotification() {
        notify(title: "磁盘监控：测试通知", body: "如果你看到了这条消息，说明预警通知可以正常送达。")
    }

    func refreshNotificationStatus() async {
        notificationStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}

extension DiskMonitor: UNUserNotificationCenterDelegate {
    // 本 App 处于前台时也展示横幅
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}
