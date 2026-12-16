import AppKit

/// 一个磁盘的占用分析会话：后台扫描、层级导航、按需细扫。窗口关闭即取消并释放。
@MainActor
final class DiskAnalyzer: ObservableObject {
    let volume: VolumeInfo

    @Published private(set) var root: DiskNode?
    @Published private(set) var liveTop: [DiskNode] = []
    @Published private(set) var isScanning = false
    @Published private(set) var files = 0
    @Published private(set) var bytes: Int64 = 0
    @Published private(set) var errors = 0
    @Published private(set) var cloudSkipped = 0
    @Published private(set) var currentPath = ""
    @Published private(set) var elapsed: TimeInterval?
    @Published private(set) var stack: [DiskNode] = []
    @Published private(set) var loadingNode: DiskNode?
    @Published var showPermissionCard: Bool

    private var scanner: TreeScanner?
    private var startedAt = Date()

    init(volume: VolumeInfo) {
        self.volume = volume
        self.showPermissionCard = !Self.hasFullDiskAccess
    }

    var current: DiskNode? { stack.last ?? root }
    var breadcrumb: [DiskNode] { root.map { [$0] + stack } ?? [] }

    // MARK: - 扫描

    func start() {
        cancel()
        showPermissionCard = false
        root = nil
        stack = []
        liveTop = []
        files = 0
        bytes = 0
        errors = 0
        cloudSkipped = 0
        elapsed = nil
        currentPath = volume.path
        isScanning = true
        startedAt = Date()

        let scanner = TreeScanner()
        self.scanner = scanner
        let (excludes, sameDevice) = TreeScanner.excludes(forVolume: volume.path)
        let minKeep = max(Int64(1 << 20), volume.used / 5000)
        let path = volume.path, name = volume.name, used = volume.used

        DispatchQueue.global(qos: .userInitiated).async {
            let result = scanner.scan(path: path, name: name, minKeep: minKeep, excludes: excludes,
                                      sameDevice: sameDevice) { p in
                let top = p.topLevel.sorted { $0.size > $1.size }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self = DiskAnalyzer.active(scanner) else { return }
                        self.files = p.files
                        self.bytes = p.bytes
                        self.errors = p.errors
                        self.cloudSkipped = p.cloudSkipped
                        self.currentPath = p.currentPath
                        self.liveTop = top
                    }
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = DiskAnalyzer.active(scanner) else { return }
                    self.finish(result, used: used)
                }
            }
        }
        Self.registry[ObjectIdentifier(scanner)] = WeakAnalyzer(self)
    }

    private func finish(_ result: ScanResult?, used: Int64) {
        if let s = scanner { Self.registry[ObjectIdentifier(s)] = nil }
        scanner = nil
        isScanning = false
        liveTop = []
        guard let r = result else { return }
        files = r.files
        errors = r.errors
        cloudSkipped = r.cloudSkipped
        elapsed = Date().timeIntervalSince(startedAt)

        // 卷的已用空间里，扫描不到的部分（快照、系统数据、同容器其他卷、无权限目录等）
        let unaccounted = used - r.root.size
        if unaccounted > max(used / 200, 100_000_000) {
            let other = DiskNode(name: "其他（系统数据、快照、其他卷或无权限读取）", kind: .other)
            other.size = unaccounted
            other.parent = r.root
            r.root.children.append(other)
            r.root.children.sort { $0.size > $1.size }
            r.root.size += unaccounted
        }
        root = r.root
    }

    func cancel() {
        if let s = scanner {
            s.cancel()
            Self.registry[ObjectIdentifier(s)] = nil
        }
        scanner = nil
        if isScanning {
            isScanning = false
            liveTop = []
        }
    }

    // MARK: - 导航

    func open(_ node: DiskNode) {
        guard !isScanning, loadingNode == nil, node.isNavigable else { return }
        guard node.isPruned else {
            stack.append(node)
            return
        }
        // 小目录在整盘扫描时被裁剪了子树，这里按需细扫
        loadingNode = node
        let path = node.path, name = node.name
        let minKeep = max(Int64(4096), node.size / 5000)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = TreeScanner().scan(path: path, name: name, minKeep: minKeep, excludes: [],
                                       sameDevice: true, progress: nil)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.loadingNode === node else { return }
                    self.loadingNode = nil
                    if let r {
                        node.children = r.root.children
                        node.children.forEach { $0.parent = node }
                        node.isPruned = false
                    }
                    if !node.children.isEmpty { self.stack.append(node) }
                }
            }
        }
    }

    func goTo(depth: Int) {
        guard depth < breadcrumb.count else { return }
        stack = Array(stack.prefix(depth))
    }

    func goUp() {
        if !stack.isEmpty { stack.removeLast() }
    }

    /// 整盘扫描结果中较大的目录（≥ 500 MB，最多 4 层、120 行），供 AI 分析参考
    func scanSummary() -> String? {
        guard let root, !isScanning else { return nil }
        var lines: [String] = []
        func walk(_ node: DiskNode, depth: Int) {
            for c in node.children where c.kind == .directory || c.kind == .file {
                guard c.size >= 500_000_000, lines.count < 120 else { continue }
                lines.append("\(Fmt.bytes(c.size))  \(c.path)")
                if depth < 4 { walk(c, depth: depth + 1) }
            }
        }
        walk(root, depth: 1)
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: - 系统交互

    func reveal(_ node: DiskNode) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.path)])
    }

    func copyPath(_ node: DiskNode) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(node.path, forType: .string)
    }

    nonisolated static var hasFullDiskAccess: Bool {
        let fd = Darwin.open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        if fd >= 0 { Darwin.close(fd); return true }
        return false
    }

    static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    static func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // 后台回调找回对应的分析会话（会话已关闭/重扫则丢弃结果）
    private struct WeakAnalyzer { weak var value: DiskAnalyzer?; init(_ v: DiskAnalyzer) { value = v } }
    private static var registry: [ObjectIdentifier: WeakAnalyzer] = [:]
    private static func active(_ scanner: TreeScanner) -> DiskAnalyzer? {
        guard let a = registry[ObjectIdentifier(scanner)]?.value, a.scanner === scanner else { return nil }
        return a
    }
}
