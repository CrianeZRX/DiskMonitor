import AppKit

/// 「清理建议」窗口的状态：内置规则检查、AI 深入分析、执行清理。窗口关闭即取消并释放。
@MainActor
final class CleanupModel: ObservableObject {
    enum AIState: Equatable {
        case idle
        case running(AIEngine)
        case done(AIEngine, added: Int)
        case failed(String)
    }

    @Published private(set) var candidates: [CleanupCandidate] = []
    @Published var selection: Set<String> = []
    @Published private(set) var isScanning = false
    @Published private(set) var scanStep = ""
    @Published private(set) var isCleaning = false
    @Published private(set) var message: String?
    @Published private(set) var volume: VolumeInfo?
    @Published private(set) var ai: AIState = .idle
    @Published private(set) var aiActivity: [String] = []
    @Published private(set) var aiSummary: String?
    @Published private(set) var hasFullDiskAccess = DiskAnalyzer.hasFullDiskAccess

    /// 由「磁盘占用分析」窗口传入的整盘扫描摘要，供 AI 参考
    var scanSummary: String?

    private var scanToken = UUID()
    private var scanCancelled = false
    private var runner: AIRunner?

    init() {
        volume = Self.systemVolume()
        Self.registry[id] = Weak(self)
    }

    private let id = UUID()

    static func systemVolume() -> VolumeInfo? {
        DiskMonitor.readVolumes().first { $0.path == "/" }
    }

    // MARK: - 分组与统计

    var groups: [(category: String, items: [CleanupCandidate])] {
        let dict = Dictionary(grouping: candidates, by: \.category)
        return CleanupCategory.order.compactMap { cat in
            guard let items = dict[cat], !items.isEmpty else { return nil }
            return (cat, items.sorted { $0.size > $1.size })
        }
    }

    var selectedItems: [CleanupCandidate] { candidates.filter { selection.contains($0.id) } }
    var selectedSize: Int64 { selectedItems.reduce(0) { $0 + $1.size } }
    var totalSize: Int64 { candidates.reduce(0) { $0 + $1.size } }

    func selectAllSafe() {
        selection = Set(candidates.filter { $0.risk == .safe && $0.source == .rule }.map(\.id))
    }

    // MARK: - 内置规则检查

    func scan(keepAI: Bool = false) {
        let token = UUID()
        scanToken = token
        scanCancelled = false
        isScanning = true
        scanStep = ""
        volume = Self.systemVolume()
        hasFullDiskAccess = DiskAnalyzer.hasFullDiskAccess
        let fda = hasFullDiskAccess
        let previousAI = keepAI ? candidates.filter { $0.source == .ai } : []

        DispatchQueue.global(qos: .userInitiated).async {
            let found = CleanupRules.discover(fullDiskAccess: fda, progress: { step in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let m = CleanupModel.current(token) else { return }
                        m.scanStep = step
                    }
                }
            }, isCancelled: {
                DispatchQueue.main.sync { MainActor.assumeIsolated { CleanupModel.current(token)?.scanCancelled ?? true } }
            })
            // AI 建议：保留仍然存在的项，并重新计算大小
            let keptAI: [CleanupCandidate] = previousAI.compactMap { c in
                guard FS.exists(c.paths[0]) else { return nil }
                var c = c
                c.size = FS.size(c.paths)
                return c.size >= CleanupRules.minSize ? c : nil
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let m = CleanupModel.current(token) else { return }
                    m.isScanning = false
                    m.candidates = found + keptAI
                    m.selection = Set(found.filter { $0.risk == .safe }.map(\.id))
                }
            }
        }
    }

    func cancel() {
        scanCancelled = true
        scanToken = UUID()
        isScanning = false
        runner?.cancel()
        runner = nil
    }

    // MARK: - 执行清理

    /// - permanent: true 永久删除（立即释放空间）；false 移到废纸篓（可以恢复）
    func clean(permanent: Bool) {
        let items = selectedItems
        guard !items.isEmpty, !isCleaning else { return }
        isCleaning = true
        message = nil
        let before = Self.systemVolume()?.available ?? 0
        let estimated = items.reduce(0) { $0 + $1.size }

        DispatchQueue.global(qos: .userInitiated).async {
            var failures: [String] = []
            var trashedAny = false
            for item in items {
                for p in item.paths {
                    let url = URL(fileURLWithPath: p)
                    guard CleanupSafety.isDeletable(p) else {
                        failures.append("\(FS.abbreviate(p))：受保护的位置，已跳过")
                        continue
                    }
                    guard FS.exists(p) else { continue }
                    do {
                        if permanent || item.permanentOnly {
                            try FileManager.default.removeItem(at: url)
                        } else {
                            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                            trashedAny = true
                        }
                    } catch {
                        failures.append("\(FS.abbreviate(p))：\((error as NSError).localizedDescription)")
                    }
                }
            }
            DiskMonitor.log("清理 \(items.count) 项（\(permanent ? "永久删除" : "移到废纸篓")），预计 \(Fmt.bytes(estimated))"
                            + (failures.isEmpty ? "" : "，\(failures.count) 个失败"))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let after = Self.systemVolume()?.available ?? before
                    var msg: String
                    if trashedAny && !permanent {
                        msg = "已把 \(items.count) 项（约 \(Fmt.bytes(estimated))）移到废纸篓。清空废纸篓后才会真正释放空间。"
                    } else {
                        msg = "已清理 \(items.count) 项，剩余空间 \(Fmt.bytes(before)) → \(Fmt.bytes(after))（多出 \(Fmt.bytes(max(0, after - before)))）。"
                    }
                    if !failures.isEmpty {
                        msg += "\n\(failures.count) 项没有删掉：" + failures.prefix(4).joined(separator: "；")
                            + (failures.count > 4 ? " …" : "")
                    }
                    self.isCleaning = false
                    self.message = msg
                    DiskMonitor.shared.refresh()
                    self.scan(keepAI: true)
                }
            }
        }
    }

    func reveal(_ c: CleanupCandidate) {
        let urls = c.paths.prefix(20).map { URL(fileURLWithPath: $0) }.filter { FS.exists($0.path) }
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(Array(urls)) }
    }

    func copyPaths(_ c: CleanupCandidate) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(c.paths.joined(separator: "\n"), forType: .string)
    }

    // MARK: - AI 深入分析

    func runAI(_ engine: AIEngine) {
        if case .running = ai { return }
        let settings = AIConfig.shared.settings
        guard let exe = engine.resolve(settings) else {
            ai = .failed(AIAdvisorError.notFound(engine).localizedDescription)
            return
        }
        ai = .running(engine)
        aiActivity = ["正在启动 \(engine.name)…（\(FS.abbreviate(exe))）"]
        aiSummary = nil

        let known = candidates
        let prompt = AIAdvisor.prompt(volume: volume, known: known, scanSummary: scanSummary)
        let r = AIRunner(engine: engine)
        runner = r
        r.start(executable: exe, prompt: prompt, proxy: ProxyResolver.url(for: settings),
                onActivity: { line in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let m = CleanupModel.active(r) else { return }
                            m.aiActivity = Array((m.aiActivity + [line]).suffix(5))
                        }
                    }
                },
                completion: { result in
                    // 解析与计算大小放在后台
                    let outcome: Result<(AIReport, [CleanupCandidate]), Error> = result.flatMap { text in
                        guard let report = AIAdvisor.parse(text) else {
                            return .failure(AIAdvisorError.unparsable(text))
                        }
                        return .success((report, AIAdvisor.candidates(from: report, existing: known)))
                    }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let m = CleanupModel.active(r) else { return }
                            m.runner = nil
                            switch outcome {
                            case .success(let (report, items)):
                                let existing = Set(m.candidates.map(\.id))
                                let fresh = items.filter { !existing.contains($0.id) }
                                m.candidates += fresh
                                m.aiSummary = report.summary
                                m.ai = .done(engine, added: fresh.count)
                            case .failure(let error):
                                m.ai = .failed(error.localizedDescription)
                            }
                        }
                    }
                })
    }

    func stopAI() {
        runner?.cancel()
        runner = nil
        ai = .idle
        aiActivity = []
    }

    // 后台回调找回对应的窗口模型（窗口已关闭则丢弃结果）
    private struct Weak { weak var value: CleanupModel?; init(_ v: CleanupModel) { value = v } }
    private static var registry: [UUID: Weak] = [:]
    private static func current(_ token: UUID) -> CleanupModel? {
        registry = registry.filter { $0.value.value != nil }
        return registry.values.lazy.compactMap(\.value).first { $0.scanToken == token }
    }
    private static func active(_ r: AIRunner) -> CleanupModel? {
        for w in registry.values { if let m = w.value, m.runner === r { return m } }
        return nil
    }
}
