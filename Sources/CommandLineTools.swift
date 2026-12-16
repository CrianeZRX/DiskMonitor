import Foundation

/// 命令行模式（便于排查问题和自动化）：
///   DiskMonitor --list-cleanup            列出内置规则找到的清理建议
///   DiskMonitor --ai-analyze claude|codex 运行一次 AI 分析并打印结果（只读，不删除任何东西）
///   DiskMonitor --version
///   open -a DiskMonitor --args --show-cleanup   启动并直接打开「清理建议」窗口
@MainActor
enum CommandLineTools {
    static func handle(_ args: [String]) -> Bool {
        if args.contains("--version") {
            let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            print("DiskMonitor \(v)")
            return true
        }
        if args.contains("--list-cleanup") {
            let items = discover()
            for c in items {
                let tag = c.risk == .safe ? "可放心" : "请确认"
                print("[\(c.category)] \(Fmt.bytes(c.size))\t\(tag)\t\(c.title)\t\(FS.abbreviate(c.paths[0]))"
                      + (c.paths.count > 1 ? " 等 \(c.paths.count) 项" : ""))
            }
            print("合计 \(items.count) 项，\(Fmt.bytes(items.reduce(0) { $0 + $1.size }))")
            return true
        }
        if let i = args.firstIndex(of: "--ai-analyze") {
            let name = i + 1 < args.count ? args[i + 1] : "claude"
            guard let engine = AIEngine(rawValue: name) else {
                print("未知的引擎：\(name)（可选 claude、codex）")
                exit(2)
            }
            exit(runAI(engine))
        }
        return false
    }

    private static func discover() -> [CleanupCandidate] {
        CleanupRules.discover(progress: { FileHandle.standardError.write(Data("检查 \($0)…\n".utf8)) },
                              isCancelled: { false })
    }

    private static func runAI(_ engine: AIEngine) -> Int32 {
        let settings = AIConfig.shared.settings
        guard let exe = engine.resolve(settings) else {
            print(AIAdvisorError.notFound(engine).localizedDescription)
            return 1
        }
        let known = discover()
        let volume = DiskMonitor.readVolumes().first { $0.path == "/" }
        let prompt = AIAdvisor.prompt(volume: volume, known: known, scanSummary: nil)
        let proxy = ProxyResolver.url(for: settings)
        FileHandle.standardError.write(Data("使用 \(exe)\n代理：\(proxy ?? "无")\n".utf8))

        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var output: Result<String, Error> = .failure(AIAdvisorError.failed("未运行"))
        let runner = AIRunner(engine: engine)
        runner.start(executable: exe, prompt: prompt, proxy: proxy,
                     onActivity: { FileHandle.standardError.write(Data("  \($0)\n".utf8)) },
                     completion: { output = $0; done.signal() })
        done.wait()

        switch output {
        case .failure(let e):
            print("失败：\(e.localizedDescription)")
            return 1
        case .success(let text):
            guard let report = AIAdvisor.parse(text) else {
                print(AIAdvisorError.unparsable(text).localizedDescription)
                return 1
            }
            print("总结：\(report.summary ?? "")")
            print("AI 原始建议 \(report.items.count) 项；通过校验 ↓")
            for c in AIAdvisor.candidates(from: report, existing: known) {
                print("\(Fmt.bytes(c.size))\t\(c.risk == .safe ? "可重建" : "请确认")\t\(c.title)\t\(FS.abbreviate(c.paths[0]))\n\t\(c.detail)")
            }
            return 0
        }
    }
}
