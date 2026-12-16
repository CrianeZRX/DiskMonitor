import Foundation
import CFNetwork

// MARK: - 设置

enum ProxyMode: String, Codable, CaseIterable, Identifiable {
    case system, custom, none
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: return "使用系统代理"
        case .custom: return "自定义"
        case .none: return "不设置（沿用工具自身配置）"
        }
    }
}

struct AISettings: Codable, Equatable {
    var claudePath = ""
    var codexPath = ""
    var proxyMode = ProxyMode.system
    var proxyURL = ""

    init() {}

    // 逐项读取，以后新增字段时旧配置也能正常解码
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        claudePath = try c.decodeIfPresent(String.self, forKey: .claudePath) ?? ""
        codexPath = try c.decodeIfPresent(String.self, forKey: .codexPath) ?? ""
        proxyMode = (try? c.decodeIfPresent(ProxyMode.self, forKey: .proxyMode)) ?? .system
        proxyURL = try c.decodeIfPresent(String.self, forKey: .proxyURL) ?? ""
    }
}

@MainActor
final class AIConfig: ObservableObject {
    static let shared = AIConfig()
    private static let key = "DiskMonitor.ai.v1"

    @Published var settings: AISettings {
        didSet {
            if let data = try? JSONEncoder().encode(settings) {
                UserDefaults.standard.set(data, forKey: Self.key)
            }
        }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let s = try? JSONDecoder().decode(AISettings.self, from: data) {
            settings = s
        } else {
            settings = AISettings()
        }
    }
}

// MARK: - 本机 AI 工具

enum AIEngine: String, CaseIterable, Identifiable {
    case claude, codex
    var id: String { rawValue }
    var name: String { self == .claude ? "Claude Code" : "Codex" }

    func customPath(in s: AISettings) -> String { self == .claude ? s.claudePath : s.codexPath }

    /// 用户指定的路径优先，否则自动查找（命令行安装、Claude 桌面版 / ChatGPT 桌面版自带的版本）
    func resolve(_ s: AISettings) -> String? {
        let custom = FS.expand(customPath(in: s))
        if !custom.isEmpty { return FileManager.default.isExecutableFile(atPath: custom) ? custom : nil }
        return detect()
    }

    func detect() -> String? {
        let home = FS.home
        let fm = FileManager.default
        var candidates: [String]
        switch self {
        case .claude:
            candidates = ["/.local/bin/claude", "/.claude/local/claude"].map { home + $0 }
                + ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            // Claude 桌面版自带的 Claude Code：.../claude-code/<版本>/<hash>/claude.app/Contents/MacOS/claude
            let base = home + "/Library/Application Support/Claude/claude-code"
            for version in FS.children(base).sorted(by: Self.newerVersionFirst) {
                for hash in FS.children(version) {
                    candidates.append(hash + "/claude.app/Contents/MacOS/claude")
                    candidates.append(hash + "/claude")
                }
            }
        case .codex:
            candidates = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
                + ["/.local/bin/codex", "/.npm-global/bin/codex"].map { home + $0 }
                + ["/Applications/Codex.app/Contents/Resources/codex",
                   "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"]
            // VS Code 的 ChatGPT / Codex 扩展自带的命令行
            let ext = FS.children(home + "/.vscode/extensions")
                .filter { ($0 as NSString).lastPathComponent.hasPrefix("openai.chatgpt-") }
                .sorted(by: Self.newerVersionFirst)
            for e in ext {
                candidates += FS.children(e + "/bin").map { $0 + "/codex" }
            }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private static func newerVersionFirst(_ a: String, _ b: String) -> Bool {
        let na = (a as NSString).lastPathComponent, nb = (b as NSString).lastPathComponent
        return na.compare(nb, options: .numeric) == .orderedDescending
    }
}

/// 网络代理：从图形界面启动的命令行工具拿不到终端里设置的代理，这里补上
enum ProxyResolver {
    static func url(for s: AISettings) -> String? {
        switch s.proxyMode {
        case .none:
            return nil
        case .custom:
            let u = s.proxyURL.trimmingCharacters(in: .whitespaces)
            return u.isEmpty ? nil : u
        case .system:
            guard let dict = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
                return nil
            }
            for (enable, host, port) in [("HTTPSEnable", "HTTPSProxy", "HTTPSPort"),
                                         ("HTTPEnable", "HTTPProxy", "HTTPPort")] {
                if (dict[enable] as? Int) == 1, let h = dict[host] as? String, !h.isEmpty,
                   let p = dict[port] as? Int {
                    return "http://\(h):\(p)"
                }
            }
            if (dict["SOCKSEnable"] as? Int) == 1, let h = dict["SOCKSProxy"] as? String,
               let p = dict["SOCKSPort"] as? Int {
                return "socks5://\(h):\(p)"
            }
            return nil
        }
    }
}

// MARK: - 一次 AI 分析

struct AIReport: Decodable {
    struct Item: Decodable {
        let path: String
        let title: String?
        let reason: String?
        let risk: String?
    }
    let summary: String?
    let items: [Item]
}

enum AIAdvisorError: LocalizedError {
    case notFound(AIEngine)
    case failed(String)
    case unparsable(String)

    var errorDescription: String? {
        switch self {
        case .notFound(let e):
            return "没有找到 \(e.name)。请先安装并登录它，或在「设置 › AI 深入分析」里指定可执行文件的路径。"
        case .failed(let msg): return msg
        case .unparsable(let text):
            return "AI 的回复里没有可识别的清理清单。回复开头：\(text.prefix(300))"
        }
    }
}

/// 在后台运行本机的 Claude Code 或 Codex，只读地分析可以清理什么。
/// 两个工具都被限制为只读：Claude Code 只允许 Read/Glob/Grep 和 du/ls/stat/df 命令；Codex 运行在 read-only 沙盒中。
final class AIRunner: @unchecked Sendable {
    let engine: AIEngine
    private let process = Process()
    private let lock = NSLock()
    private var stdoutBuffer = Data()
    private var stderrTail: [String] = []
    private var pendingLine = Data()
    private var finalText: String?
    private var cancelled = false
    private var outputFile: URL?

    init(engine: AIEngine) { self.engine = engine }

    func cancel() {
        lock.withLock { cancelled = true }
        if process.isRunning { process.terminate() }
    }

    /// - onActivity: 实时进度（一行简短描述），在后台线程回调
    /// - completion: 最终文本或错误，在后台线程回调
    func start(executable: String, prompt: String, proxy: String?,
               onActivity: @escaping @Sendable (String) -> Void,
               completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        var env = ProcessInfo.processInfo.environment
        let home = FS.home
        env["PATH"] = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
                       "/usr/bin", "/bin", "/usr/sbin", "/sbin"].joined(separator: ":")
        env["HOME"] = home
        env["NO_COLOR"] = "1"
        if let proxy {
            for k in ["HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy"] { env[k] = proxy }
            env["NO_PROXY"] = "localhost,127.0.0.1,::1"
            env["no_proxy"] = "localhost,127.0.0.1,::1"
        }

        var args: [String]
        switch engine {
        case .claude:
            args = ["-p", "--output-format", "stream-json", "--verbose",
                    "--no-session-persistence", "--strict-mcp-config",
                    "--tools", "Read,Glob,Grep,Bash",
                    "--allowedTools", "Read,Glob,Grep,Bash(du:*),Bash(ls:*),Bash(stat:*),Bash(df:*)",
                    "--disallowedTools", "Edit,Write,NotebookEdit,WebFetch,WebSearch"]
            if let proxy, let json = try? JSONSerialization.data(withJSONObject: ["env": [
                "HTTPS_PROXY": proxy, "HTTP_PROXY": proxy, "NO_PROXY": "localhost,127.0.0.1,::1"]]),
               let s = String(data: json, encoding: .utf8) {
                // 显式选择的代理优先于 ~/.claude/settings.json 里的设置
                args += ["--settings", s]
            }
        case .codex:
            let out = FileManager.default.temporaryDirectory
                .appendingPathComponent("diskmonitor-codex-\(UUID().uuidString).txt")
            outputFile = out
            args = ["exec", "--sandbox", "read-only", "--skip-git-repo-check", "--ephemeral",
                    "--color", "never", "-C", home, "-o", out.path, "-"]
        }

        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.environment = env
        process.currentDirectoryURL = URL(fileURLWithPath: home)

        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard let self, !data.isEmpty else { return }
            self.consumeStdout(data, onActivity: onActivity)
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard let self, !data.isEmpty, let s = String(data: data, encoding: .utf8) else { return }
            let lines = s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            self.lock.withLock { self.stderrTail = Array((self.stderrTail + lines).suffix(20)) }
            if self.engine == .codex, let last = lines.last { onActivity(String(last.prefix(160))) }
        }

        // 最长 15 分钟
        let timeout = DispatchWorkItem { [weak self] in self?.process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15 * 60, execute: timeout)

        process.terminationHandler = { [weak self] p in
            timeout.cancel()
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            guard let self else { return }
            // 读完管道里剩余的输出
            let rest = stdout.fileHandleForReading.readDataToEndOfFile()
            if !rest.isEmpty { self.consumeStdout(rest, onActivity: onActivity) }
            completion(self.result(status: p.terminationStatus))
        }

        do {
            try process.run()
        } catch {
            completion(.failure(AIAdvisorError.failed("无法启动 \(engine.name)：\(error.localizedDescription)")))
            return
        }
        // 子进程可能提前退出：用会抛错的写入接口，避免 EPIPE 让本 App 崩溃（SIGPIPE 已在启动时忽略）
        try? stdin.fileHandleForWriting.write(contentsOf: Data(prompt.utf8))
        try? stdin.fileHandleForWriting.close()
    }

    private func result(status: Int32) -> Result<String, Error> {
        let (cancelled, tail, final, raw) = lock.withLock {
            (self.cancelled, stderrTail, finalText, String(data: stdoutBuffer, encoding: .utf8) ?? "")
        }
        if cancelled { return .failure(AIAdvisorError.failed("已停止")) }

        var text = final
        if engine == .codex, let out = outputFile {
            text = (try? String(contentsOf: out, encoding: .utf8)) ?? raw
            try? FileManager.default.removeItem(at: out)
        }
        if status != 0 || (text ?? "").isEmpty {
            let detail = (tail.suffix(6) + [text ?? ""]).joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(AIAdvisorError.failed(
                "\(engine.name) 运行失败（退出码 \(status)）。"
                + (detail.isEmpty ? "请确认它已登录，并检查网络代理设置。" : "\n\(detail.prefix(600))")))
        }
        return .success(text ?? "")
    }

    /// Claude Code 的 stream-json：每行一个事件，从中提取进度和最终结果
    private func consumeStdout(_ data: Data, onActivity: @Sendable (String) -> Void) {
        var lines: [Data] = []
        lock.withLock {
            stdoutBuffer.append(data)
            guard engine == .claude else { return }
            pendingLine.append(data)
            while let nl = pendingLine.firstIndex(of: 0x0A) {
                lines.append(pendingLine[pendingLine.startIndex..<nl])
                pendingLine.removeSubrange(pendingLine.startIndex...nl)
            }
        }
        if engine == .codex {
            if let s = String(data: data, encoding: .utf8),
               let last = s.split(whereSeparator: \.isNewline).last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                onActivity(String(last.prefix(160)))
            }
            return
        }
        for line in lines {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "result" {
                let text = obj["result"] as? String ?? ""
                let isError = obj["is_error"] as? Bool ?? false
                lock.withLock { finalText = isError ? nil : text }
                if isError { lock.withLock { stderrTail.append(text) } }
            } else if type == "assistant",
                      let msg = obj["message"] as? [String: Any],
                      let content = msg["content"] as? [[String: Any]] {
                for c in content {
                    if c["type"] as? String == "tool_use" {
                        let input = c["input"] as? [String: Any] ?? [:]
                        let what = (input["command"] ?? input["file_path"] ?? input["pattern"] ?? input["path"])
                            .map { "\($0)" } ?? ""
                        onActivity("▸ \(c["name"] as? String ?? "工具")  \(what.prefix(140))")
                    } else if c["type"] as? String == "text", let t = c["text"] as? String,
                              let first = t.split(whereSeparator: \.isNewline).first {
                        onActivity(String(first.prefix(160)))
                    }
                }
            }
        }
    }
}

// MARK: - 提示词与结果解析

enum AIAdvisor {
    static func prompt(volume: VolumeInfo?, known: [CleanupCandidate], scanSummary: String?) -> String {
        var s = """
        你是 macOS 磁盘清理顾问。目标：找出这台 Mac 的系统盘上还可以释放空间的内容，供用户勾选后由 App 清理。

        规则：
        - 只做只读检查（可以用 du、ls、stat、df，以及读取文件），绝对不要删除、移动、修改任何文件。
        - 重点看：主目录下的隐藏目录（~/.xxx）、~/Library/Application Support、~/Library/Containers、开发工具和 AI 工具的数据、虚拟机、游戏、下载目录、大型模型文件等。
        - 不要建议：/System、/usr、/bin、/sbin、/Library 下的系统组件、钥匙串、照片图库、iCloud 云盘、邮件、用户文稿和代码仓库本身。
        - 只列出单项 ≥ 100 MB 的内容，最多 15 项。路径必须是存在的绝对路径（以 / 或 ~/ 开头），尽量具体到可以整体删除的那一层目录或文件。
        - 不要重复下面「已找到的清理项」里已有的路径。
        - risk 取值：safe = 缓存/临时文件，删了会自动重建；review = 删了不会自动回来，需要用户判断。
        - reason 用中文写清楚：这是什么、为什么占空间、删除后有什么影响。

        """
        if let v = volume {
            s += "\n系统盘：共 \(Fmt.bytes(v.total))，已用 \(Fmt.bytes(v.used))（\(Fmt.percent(v.usedPercent))），剩余 \(Fmt.bytes(v.available))。\n"
        }
        s += "主目录：\(FS.home)\n"
        if !known.isEmpty {
            s += "\n已找到的清理项（不要重复）：\n"
            for c in known.prefix(80) {
                let paths = c.paths.count == 1 ? c.paths[0] : "\(c.paths[0]) 等 \(c.paths.count) 项"
                s += "- \(Fmt.bytes(c.size))  \(paths)\n"
            }
        }
        if let scanSummary, !scanSummary.isEmpty {
            s += "\n最近一次整盘扫描中较大的目录（大小  路径）：\n\(scanSummary)\n"
        }
        s += """

        检查完成后，最后只输出一个 ```json 代码块，格式如下（不要输出其他 JSON）：
        ```json
        {"summary": "一两句话的总体结论", "items": [{"path": "/绝对/路径", "title": "简短名称", "reason": "这是什么、删除后有什么影响", "risk": "safe"}]}
        ```
        """
        return s
    }

    static func parse(_ text: String) -> AIReport? {
        var blocks: [String] = []
        var rest = text[...]
        while let start = rest.range(of: "```json") {
            let after = rest[start.upperBound...]
            guard let end = after.range(of: "```") else { break }
            blocks.append(String(after[..<end.lowerBound]))
            rest = after[end.upperBound...]
        }
        if let first = text.firstIndex(of: "{"), let last = text.lastIndex(of: "}"), first < last {
            blocks.append(String(text[first...last]))
        }
        for b in blocks.reversed() {
            if let data = b.data(using: .utf8), let r = try? JSONDecoder().decode(AIReport.self, from: data) {
                return r
            }
        }
        return nil
    }

    /// 校验 AI 给出的路径：必须存在、可删除、不与已有项重复，再由本 App 自己计算大小
    static func candidates(from report: AIReport, existing: [CleanupCandidate]) -> [CleanupCandidate] {
        let known = existing.flatMap(\.paths).map(FS.comparable)
        var seen = Set<String>()
        var out: [CleanupCandidate] = []
        for item in report.items {
            let p = FS.expand(item.path)
            let cmp = FS.comparable(p)
            guard FS.exists(p), CleanupSafety.isDeletable(p), seen.insert(cmp).inserted,
                  !known.contains(where: { $0 == cmp || cmp.hasPrefix($0 + "/") || $0.hasPrefix(cmp + "/") })
            else { continue }
            let size = FS.size(p)
            guard size >= CleanupRules.minSize else { continue }
            let title = item.title?.trimmingCharacters(in: .whitespaces)
            var c = CleanupCandidate(
                id: "ai:" + p, category: "AI 建议",
                title: (title?.isEmpty == false ? title! : (p as NSString).lastPathComponent),
                detail: item.reason ?? "",
                paths: [p], size: size, risk: item.risk?.lowercased() == "safe" ? .safe : .review)
            c.source = .ai
            out.append(c)
        }
        return out.sorted { $0.size > $1.size }
    }
}
